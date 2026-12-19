// Package storetest runs the cache stores against a real Redis, PostgreSQL, MariaDB or MySQL,
// and SQLite. It is a module of its own so that the drivers it needs are no dependency of
// the client: detoxify.sh/go/v2 itself requires nothing.
//
// Each test is skipped unless its variable names a server: DETOXIFY_TEST_REDIS_URL,
// DETOXIFY_TEST_POSTGRES_URL (postgres://…), DETOXIFY_TEST_MYSQL_URL (mysql://user:pass@host:port/db).
// SQLite always runs, in memory.
package storetest

import (
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"reflect"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	_ "github.com/go-sql-driver/mysql"
	_ "github.com/jackc/pgx/v5/stdlib"
	"github.com/redis/go-redis/v9"
	_ "modernc.org/sqlite"

	detoxify "detoxify.sh/go/v2"
)

const okBody = `{"model":"detoxify","scores":{"toxicity":0.9,"severe_toxicity":0.1,"obscene":0.2,` +
	`"threat":0.3,"insult":0.4,"identity_attack":0.5}}`

func random(t *testing.T) string {
	t.Helper()
	raw := make([]byte, 8)
	if _, err := rand.Read(raw); err != nil {
		t.Fatal(err)
	}
	return hex.EncodeToString(raw)
}

// api is a stand-in for the API that counts what it is asked.
func api(t *testing.T) (string, *atomic.Int32) {
	t.Helper()
	var calls atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		calls.Add(1)
		io.WriteString(w, okBody)
	}))
	t.Cleanup(server.Close)
	return server.URL, &calls
}

// exercise checks a store by itself, and then behind two clients that share it.
func exercise(t *testing.T, store detoxify.CacheStore) {
	t.Helper()
	ctx := context.Background()
	key := detoxify.CacheKeyPrefix + "test-" + random(t)

	if value, found, err := store.Get(ctx, key); found || err != nil {
		t.Fatalf("a miss: %q, %v, %v", value, found, err)
	}
	if err := store.Set(ctx, key, "first", time.Hour); err != nil {
		t.Fatal(err)
	}
	if err := store.Set(ctx, key, "second — 日本語 😀", time.Hour); err != nil {
		t.Fatalf("writing a key again: %v", err)
	}
	if value, found, err := store.Get(ctx, key); value != "second — 日本語 😀" || !found || err != nil {
		t.Fatalf("a hit: %q, %v, %v", value, found, err)
	}

	address, calls := api(t)
	text := "a text nobody else has " + random(t)
	failed := func(operation detoxify.CacheOperation, err error) {
		t.Errorf("the store's %s failed: %v", operation, err)
	}
	options := []detoxify.Option{
		detoxify.WithBaseURL(address), detoxify.WithAPIKey(""), detoxify.WithCacheStore(store),
		detoxify.WithCacheTimeout(5 * time.Second), detoxify.WithCacheErrorHandler(failed),
	}
	first, err := detoxify.New(options...).Analyze(ctx, text)
	if err != nil {
		t.Fatal(err)
	}
	second, err := detoxify.New(options...).Analyze(ctx, text)
	if err != nil {
		t.Fatal(err)
	}
	if calls.Load() != 1 || !reflect.DeepEqual(first, second) {
		t.Errorf("%d requests; %+v then %+v", calls.Load(), *first, *second)
	}
	value, found, err := store.Get(ctx, detoxify.CacheKey(address, "", text))
	if err != nil || !found || value != okBody {
		t.Errorf("the store holds %q (%v, %v), want the API's JSON", value, found, err)
	}
}

func TestRedis(t *testing.T) {
	address := os.Getenv("DETOXIFY_TEST_REDIS_URL")
	if address == "" {
		t.Skip("DETOXIFY_TEST_REDIS_URL is not set")
	}
	options, err := redis.ParseURL(address)
	if err != nil {
		t.Fatal(err)
	}
	rdb := redis.NewClient(options)
	t.Cleanup(func() { rdb.Close() })
	ctx := context.Background()

	var keys []string
	t.Cleanup(func() {
		if len(keys) > 0 {
			rdb.Del(ctx, keys...)
		}
	})
	// As the README has it, and noting the keys so that they can be removed.
	get := func(ctx context.Context, key string) (string, error) {
		return rdb.Get(ctx, key).Result()
	}
	set := func(ctx context.Context, key, value string, ttl time.Duration) error {
		keys = append(keys, key)
		return rdb.Set(ctx, key, value, ttl).Err()
	}
	exercise(t, detoxify.NewRedisStore(detoxify.RedisOptions{Get: get, Set: set, NotFound: redis.Nil}))

	// The lifetime reaches Redis, the client's and then the store's own.
	if ttl := rdb.TTL(ctx, keys[len(keys)-1]).Val(); ttl <= 5*time.Hour || ttl > 6*time.Hour {
		t.Errorf("kept for %s, want six hours", ttl)
	}
	short := detoxify.NewRedisStore(detoxify.RedisOptions{
		Get: get, Set: set, NotFound: redis.Nil, TTL: time.Second,
	})
	key := detoxify.CacheKeyPrefix + "test-" + random(t)
	if err := short.Set(ctx, key, "v", time.Hour); err != nil {
		t.Fatal(err)
	}
	if ttl := rdb.PTTL(ctx, key).Val(); ttl <= 0 || ttl > time.Second {
		t.Errorf("kept for %s, want a second", ttl)
	}
	time.Sleep(1100 * time.Millisecond)
	if _, found, err := short.Get(ctx, key); found || err != nil {
		t.Errorf("after its time: found %v, error %v", found, err)
	}
}

// sqlStore checks a SQL store in a table of its own, which is dropped afterwards.
func sqlStore(t *testing.T, db *sql.DB, dialect detoxify.SQLDialect) {
	t.Helper()
	ctx := context.Background()
	if err := db.PingContext(ctx); err != nil {
		t.Fatal(err)
	}
	table := "detoxify_cache_test_" + random(t)
	t.Cleanup(func() {
		if _, err := db.Exec("DROP TABLE IF EXISTS " + table); err != nil {
			t.Errorf("dropping %s: %v", table, err)
		}
	})
	store := detoxify.NewSQLStore(db, detoxify.SQLOptions{Dialect: dialect, Table: table})

	// Nothing made the table: a read fails, and behind a client that is only a miss.
	if _, _, err := store.Get(ctx, "k"); err == nil {
		t.Fatal("the table was there before CreateTable")
	}
	address, calls := api(t)
	var heard atomic.Int32
	client := detoxify.New(detoxify.WithBaseURL(address), detoxify.WithAPIKey(""),
		detoxify.WithCacheStore(store), detoxify.WithCacheTimeout(5*time.Second),
		detoxify.WithCacheErrorHandler(func(detoxify.CacheOperation, error) { heard.Add(1) }))
	if _, err := client.Analyze(ctx, "hi"); err != nil || calls.Load() != 1 || heard.Load() != 2 {
		t.Fatalf("without a table: error %v, %d requests, %d failures heard", err, calls.Load(), heard.Load())
	}

	if err := store.CreateTable(ctx); err != nil {
		t.Fatal(err)
	}
	if err := store.CreateTable(ctx); err != nil {
		t.Fatalf("creating it again: %v", err)
	}
	exercise(t, store)

	// A row past its time is not read, and purging removes it and no other.
	short := detoxify.NewSQLStore(db, detoxify.SQLOptions{Dialect: dialect, Table: table, TTL: time.Second})
	if err := short.Set(ctx, "short", "v", time.Hour); err != nil {
		t.Fatal(err)
	}
	if _, found, _ := short.Get(ctx, "short"); !found {
		t.Error("a row within its time was not read")
	}
	before := count(t, db, table)
	time.Sleep(1100 * time.Millisecond)
	if _, found, err := short.Get(ctx, "short"); found || err != nil {
		t.Errorf("after its time: found %v, error %v", found, err)
	}
	if err := store.PurgeExpired(ctx); err != nil {
		t.Fatal(err)
	}
	if after := count(t, db, table); after != before-1 {
		t.Errorf("%d rows before purging and %d after, want one fewer", before, after)
	}
}

func count(t *testing.T, db *sql.DB, table string) int {
	t.Helper()
	var rows int
	if err := db.QueryRow("SELECT COUNT(*) FROM " + table).Scan(&rows); err != nil {
		t.Fatal(err)
	}
	return rows
}

func TestPostgres(t *testing.T) {
	address := os.Getenv("DETOXIFY_TEST_POSTGRES_URL")
	if address == "" {
		t.Skip("DETOXIFY_TEST_POSTGRES_URL is not set")
	}
	db, err := sql.Open("pgx", address)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.Close() })
	sqlStore(t, db, detoxify.DialectPostgres)
}

func TestMySQL(t *testing.T) {
	address := os.Getenv("DETOXIFY_TEST_MYSQL_URL")
	if address == "" {
		t.Skip("DETOXIFY_TEST_MYSQL_URL is not set")
	}
	db, err := sql.Open("mysql", mysqlDSN(t, address))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.Close() })
	sqlStore(t, db, detoxify.DialectMySQL)
}

// mysqlDSN turns mysql://user:pass@host:port/db into the driver's own form.
func mysqlDSN(t *testing.T, address string) string {
	t.Helper()
	parsed, err := url.Parse(address)
	if err != nil || (parsed.Scheme != "mysql" && parsed.Scheme != "mariadb") {
		t.Fatalf("DETOXIFY_TEST_MYSQL_URL must be mysql://user:pass@host:port/db")
	}
	host := parsed.Host
	if parsed.Port() == "" {
		host += ":3306"
	}
	credentials := parsed.User.Username()
	if password, has := parsed.User.Password(); has {
		credentials += ":" + password
	}
	return fmt.Sprintf("%s@tcp(%s)/%s", credentials, host, strings.TrimPrefix(parsed.Path, "/"))
}

func TestSQLite(t *testing.T) {
	// One connection, because each connection to :memory: is a database of its own.
	db, err := sql.Open("sqlite", ":memory:")
	if err != nil {
		t.Fatal(err)
	}
	db.SetMaxOpenConns(1)
	t.Cleanup(func() { db.Close() })
	sqlStore(t, db, detoxify.DialectSQLite)
}
