package detoxify

import (
	"context"
	"database/sql"
	"database/sql/driver"
	"errors"
	"fmt"
	"io"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"
)

// fakeDB is a database/sql driver that records each statement and its values, and answers
// a query with the rows it was given.
type fakeDB struct {
	mu     sync.Mutex
	sent   []string
	answer []string // the cache_value of each row a query returns
	err    error
}

func (f *fakeDB) Connect(context.Context) (driver.Conn, error) { return fakeConn{f}, nil }
func (f *fakeDB) Driver() driver.Driver                        { return nil }

func (f *fakeDB) record(query string, args []driver.NamedValue) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	values := make([]string, len(args))
	for i, arg := range args {
		values[i] = fmt.Sprintf("%T:%v", arg.Value, arg.Value)
	}
	f.sent = append(f.sent, query+" | "+strings.Join(values, ", "))
	return f.err
}

type fakeConn struct{ db *fakeDB }

func (fakeConn) Prepare(string) (driver.Stmt, error) { return nil, errors.New("not prepared") }
func (fakeConn) Close() error                        { return nil }
func (fakeConn) Begin() (driver.Tx, error)           { return nil, errors.New("no transactions") }

func (c fakeConn) QueryContext(_ context.Context, query string, args []driver.NamedValue) (driver.Rows, error) {
	if err := c.db.record(query, args); err != nil {
		return nil, err
	}
	return &fakeRows{values: c.db.answer}, nil
}

func (c fakeConn) ExecContext(_ context.Context, query string, args []driver.NamedValue) (driver.Result, error) {
	if err := c.db.record(query, args); err != nil {
		return nil, err
	}
	return driver.RowsAffected(1), nil
}

type fakeRows struct{ values []string }

func (*fakeRows) Columns() []string { return []string{"cache_value"} }
func (*fakeRows) Close() error      { return nil }
func (r *fakeRows) Next(into []driver.Value) error {
	if len(r.values) == 0 {
		return io.EOF
	}
	into[0], r.values = r.values[0], r.values[1:]
	return nil
}

func fakeSQL(t *testing.T) (*sql.DB, *fakeDB) {
	t.Helper()
	fake := &fakeDB{}
	db := sql.OpenDB(fake)
	t.Cleanup(func() { db.Close() })
	return db, fake
}

// placed is a statement of cache.json as a driver of the dialect needs it: its table named,
// and for PostgreSQL its values numbered.
func placed(statement, table string, dialect SQLDialect) string {
	statement = strings.ReplaceAll(statement, "{table}", table)
	if dialect != DialectPostgres {
		return statement
	}
	for n := 1; strings.Contains(statement, "?"); n++ {
		statement = strings.Replace(statement, "?", "$"+strconv.Itoa(n), 1)
	}
	return statement
}

func TestSQLStatementsAreTheSharedOnes(t *testing.T) {
	file := readCacheFile(t)
	if len(file.SQL.Dialects) != 3 {
		t.Fatalf("dialects %v", file.SQL.Dialects)
	}
	for _, dialect := range file.SQL.Dialects {
		for given, table := range map[string]string{"": file.SQL.Table, "My_table2": "My_table2"} {
			got, err := NewSQLStatements(dialect, given)
			if err != nil {
				t.Fatal(err)
			}
			want := SQLStatements{
				CreateTable: placed(file.SQL.CreateTable, table, dialect),
				Get:         placed(file.SQL.Get, table, dialect),
				Set:         placed(file.SQL.Set[string(dialect)], table, dialect),
				Purge:       placed(file.SQL.Purge, table, dialect),
			}
			if got != want {
				t.Errorf("%s, table %q:\n got %+v\nwant %+v", dialect, given, got, want)
			}
		}
	}
	postgres, _ := NewSQLStatements(DialectPostgres, "")
	if !strings.Contains(postgres.Set, "VALUES ($1, $2, $3)") || strings.Contains(postgres.Get, "?") {
		t.Errorf("PostgreSQL's values are not numbered: %+v", postgres)
	}
}

func TestSQLStoreSendsTheSharedStatementsWithTheirValues(t *testing.T) {
	file := readCacheFile(t)
	at := time.Unix(1_700_000_000, 900_000_000)
	for _, dialect := range file.SQL.Dialects {
		db, fake := fakeSQL(t)
		store := NewSQLStore(db, SQLOptions{Dialect: dialect, now: func() time.Time { return at }})
		ctx := context.Background()

		if store.Statements().Get != placed(file.SQL.Get, file.SQL.Table, dialect) {
			t.Errorf("%s: Statements() = %+v", dialect, store.Statements())
		}
		if err := store.CreateTable(ctx); err != nil {
			t.Fatal(err)
		}
		if _, found, err := store.Get(ctx, "detoxify:v1:abc"); found || err != nil {
			t.Fatalf("%s: a miss: found %v, error %v", dialect, found, err)
		}
		fake.answer = []string{"the value"}
		if value, found, err := store.Get(ctx, "detoxify:v1:abc"); value != "the value" || !found || err != nil {
			t.Fatalf("%s: a hit: %q, %v, %v", dialect, value, found, err)
		}
		if err := store.Set(ctx, "detoxify:v1:abc", "{}", 6*time.Hour); err != nil {
			t.Fatal(err)
		}
		if err := store.PurgeExpired(ctx); err != nil {
			t.Fatal(err)
		}

		get := placed(file.SQL.Get, file.SQL.Table, dialect) + " | string:detoxify:v1:abc, int64:1700000000"
		want := []string{
			placed(file.SQL.CreateTable, file.SQL.Table, dialect) + " | ",
			get,
			get,
			placed(file.SQL.Set[string(dialect)], file.SQL.Table, dialect) +
				" | string:detoxify:v1:abc, string:{}, int64:1700021600",
			placed(file.SQL.Purge, file.SQL.Table, dialect) + " | int64:1700000000",
		}
		if strings.Join(fake.sent, "\n") != strings.Join(want, "\n") {
			t.Errorf("%s sent:\n%s\nwant:\n%s", dialect, strings.Join(fake.sent, "\n"), strings.Join(want, "\n"))
		}
	}
}

func TestSQLStoreUsesItsOwnTableAndLifetime(t *testing.T) {
	db, fake := fakeSQL(t)
	store := NewSQLStore(db, SQLOptions{
		Dialect: DialectMySQL, Table: "scores", TTL: 90 * time.Second,
		now: func() time.Time { return time.Unix(1000, 0) },
	})
	if err := store.Set(context.Background(), "k", "v", 6*time.Hour); err != nil {
		t.Fatal(err)
	}
	want := "INSERT INTO scores (cache_key, cache_value, expires_at) VALUES (?, ?, ?) " +
		"ON DUPLICATE KEY UPDATE cache_value = VALUES(cache_value), expires_at = VALUES(expires_at)" +
		" | string:k, string:v, int64:1090"
	if len(fake.sent) != 1 || fake.sent[0] != want {
		t.Errorf("sent %q", fake.sent)
	}
}

func TestSQLStoreReturnsTheDatabasesErrors(t *testing.T) {
	db, fake := fakeSQL(t)
	fake.err = errors.New("relation does not exist")
	store := NewSQLStore(db, SQLOptions{Dialect: DialectSQLite})
	ctx := context.Background()

	if _, found, err := store.Get(ctx, "k"); found || !errors.Is(err, fake.err) {
		t.Errorf("Get: found %v, error %v", found, err)
	}
	for name, err := range map[string]error{
		"Set":          store.Set(ctx, "k", "v", time.Hour),
		"CreateTable":  store.CreateTable(ctx),
		"PurgeExpired": store.PurgeExpired(ctx),
	} {
		if !errors.Is(err, fake.err) {
			t.Errorf("%s: %v", name, err)
		}
	}
}

func TestSQLStoreBehindAClient(t *testing.T) {
	s, calls := server(t, ok)
	db, fake := fakeSQL(t)
	var errs heard
	client := New(WithBaseURL(s.URL), WithAPIKey(""), WithCacheErrorHandler(errs.handler),
		WithCacheStore(NewSQLStore(db, SQLOptions{Dialect: DialectPostgres})))

	if _, err := client.Analyze(context.Background(), "hi"); err != nil || calls.Load() != 1 {
		t.Fatalf("%d requests, error %v", calls.Load(), err)
	}
	if len(fake.sent) != 2 || !strings.Contains(fake.sent[1], "string:"+okEncoded) {
		t.Fatalf("sent %q", fake.sent)
	}
	fake.answer = []string{okEncoded}
	result, err := client.Analyze(context.Background(), "hi")
	if err != nil || calls.Load() != 1 || result.Scores.Toxicity != 0.9 {
		t.Errorf("%d requests, error %v, result %+v", calls.Load(), err, result)
	}
	if errs.list() != "" {
		t.Errorf("heard %v", errs.errs)
	}
}

func TestATableThatIsNotAPlainNameIsRefused(t *testing.T) {
	db, fake := fakeSQL(t)
	for _, table := range []string{
		"1table", "my-table", "my table", "public.cache", `"quoted"`, "cache;DROP TABLE users",
		"cache--", "tablé", "cache\n", " cache", "`cache`", "cache)",
	} {
		if _, err := NewSQLStatements(DialectPostgres, table); err == nil {
			t.Errorf("NewSQLStatements took the table %q", table)
		}
		func() {
			defer func() {
				if recover() == nil {
					t.Errorf("NewSQLStore took the table %q", table)
				}
			}()
			NewSQLStore(db, SQLOptions{Dialect: DialectPostgres, Table: table})
		}()
	}
	for _, table := range []string{"detoxify_cache", "_c", "Cache2", "a"} {
		if _, err := NewSQLStatements(DialectSQLite, table); err != nil {
			t.Errorf("the table %q was refused: %v", table, err)
		}
	}
	if len(fake.sent) != 0 {
		t.Errorf("something was sent: %q", fake.sent)
	}
}

func TestSQLStoreRefusesWhatCannotWork(t *testing.T) {
	db, _ := fakeSQL(t)
	if _, err := NewSQLStatements("oracle", ""); err == nil {
		t.Error("an unknown dialect was taken")
	}
	for name, build := range map[string]func(){
		"no dialect":      func() { NewSQLStore(db, SQLOptions{}) },
		"unknown dialect": func() { NewSQLStore(db, SQLOptions{Dialect: "oracle"}) },
		"no database":     func() { NewSQLStore(nil, SQLOptions{Dialect: DialectPostgres}) },
		"a tiny TTL": func() {
			NewSQLStore(db, SQLOptions{Dialect: DialectPostgres, TTL: time.Millisecond})
		},
	} {
		func() {
			defer func() {
				if recover() == nil {
					t.Errorf("%s did not panic", name)
				}
			}()
			build()
		}()
	}
}
