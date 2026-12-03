package sh.detoxify.client;

import java.math.BigDecimal;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * Just enough JSON for this client: reading a response into maps, lists, strings, doubles,
 * booleans and nulls, and writing one string. Carried here so that the library has no
 * dependencies and does not force a JSON library's version on its users.
 */
final class Json {
  private final String text;
  private int at;

  private Json(String text) {
    this.text = text;
  }

  /** Parses a whole document. Throws {@link IllegalArgumentException} if it is not JSON. */
  static Object parse(String text) {
    Json reader = new Json(text);
    Object value = reader.value();

    reader.skipSpace();
    if (reader.at != text.length()) throw reader.fail("trailing text");
    return value;
  }

  /** A string as a JSON string literal. */
  static String quote(String value) {
    StringBuilder out = new StringBuilder(value.length() + 2).append('"');

    for (int i = 0; i < value.length(); i++) {
      char c = value.charAt(i);

      switch (c) {
        case '"':
          out.append("\\\"");
          break;
        case '\\':
          out.append("\\\\");
          break;
        case '\n':
          out.append("\\n");
          break;
        case '\r':
          out.append("\\r");
          break;
        case '\t':
          out.append("\\t");
          break;
        case '\b':
          out.append("\\b");
          break;
        case '\f':
          out.append("\\f");
          break;
        default:
          if (c < 0x20) out.append(String.format("\\u%04x", (int) c));
          else out.append(c);
      }
    }
    return out.append('"').toString();
  }

  private Object value() {
    skipSpace();
    if (at >= text.length()) throw fail("unexpected end");
    char c = text.charAt(at);

    switch (c) {
      case '{':
        return object();
      case '[':
        return array();
      case '"':
        return string();
      case 't':
        return literal("true", Boolean.TRUE);
      case 'f':
        return literal("false", Boolean.FALSE);
      case 'n':
        return literal("null", null);
      default:
        if (c == '-' || (c >= '0' && c <= '9')) return number();
        throw fail("unexpected character");
    }
  }

  private Map<String, Object> object() {
    Map<String, Object> result = new LinkedHashMap<>();

    at++;
    skipSpace();
    if (peek() == '}') {
      at++;
      return result;
    }
    while (true) {
      skipSpace();
      if (peek() != '"') throw fail("expected a key");
      String key = string();

      skipSpace();
      expect(':');
      result.put(key, value());
      skipSpace();
      if (peek() == ',') {
        at++;
      } else {
        expect('}');
        return result;
      }
    }
  }

  private List<Object> array() {
    List<Object> result = new ArrayList<>();

    at++;
    skipSpace();
    if (peek() == ']') {
      at++;
      return result;
    }
    while (true) {
      result.add(value());
      skipSpace();
      if (peek() == ',') {
        at++;
      } else {
        expect(']');
        return result;
      }
    }
  }

  private String string() {
    StringBuilder out = new StringBuilder();

    at++;
    while (true) {
      if (at >= text.length()) throw fail("unterminated string");
      char c = text.charAt(at++);

      if (c == '"') return out.toString();
      if (c < 0x20) throw fail("control character in string");
      if (c != '\\') {
        out.append(c);
        continue;
      }
      if (at >= text.length()) throw fail("unterminated escape");
      char escaped = text.charAt(at++);

      switch (escaped) {
        case '"':
        case '\\':
        case '/':
          out.append(escaped);
          break;
        case 'b':
          out.append('\b');
          break;
        case 'f':
          out.append('\f');
          break;
        case 'n':
          out.append('\n');
          break;
        case 'r':
          out.append('\r');
          break;
        case 't':
          out.append('\t');
          break;
        case 'u':
          if (at + 4 > text.length()) throw fail("short unicode escape");
          try {
            out.append((char) Integer.parseInt(text.substring(at, at + 4), 16));
          } catch (NumberFormatException e) {
            throw fail("bad unicode escape");
          }
          at += 4;
          break;
        default:
          throw fail("bad escape");
      }
    }
  }

  private Double number() {
    int start = at;

    if (peek() == '-') at++;
    while (at < text.length() && "0123456789.eE+-".indexOf(text.charAt(at)) >= 0) at++;
    try {
      return new BigDecimal(text.substring(start, at)).doubleValue();
    } catch (NumberFormatException e) {
      throw fail("bad number");
    }
  }

  private Object literal(String word, Object value) {
    if (!text.startsWith(word, at)) throw fail("unexpected word");
    at += word.length();
    return value;
  }

  private void expect(char c) {
    if (peek() != c) throw fail("expected '" + c + "'");
    at++;
  }

  private char peek() {
    return at < text.length() ? text.charAt(at) : '\0';
  }

  private void skipSpace() {
    while (at < text.length() && " \t\r\n".indexOf(text.charAt(at)) >= 0) at++;
  }

  private IllegalArgumentException fail(String why) {
    return new IllegalArgumentException("Not JSON at " + at + ": " + why);
  }
}
