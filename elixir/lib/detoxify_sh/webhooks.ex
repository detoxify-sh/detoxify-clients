defmodule DetoxifySh.Webhooks do
  @moduledoc """
  What an asynchronous call needs that is not a request: the id a text's result has
  (`result_id/2`), and checking that a webhook delivery is genuine (`verify/4`). Neither needs
  a client, a key or a mode.

  In a Plug or Phoenix application, give `verify/4` the request's headers and its body as it
  arrived:

      {:ok, body, conn} = Plug.Conn.read_body(conn)

      case DetoxifySh.Webhooks.verify(secret, conn.req_headers, body) do
        {:ok, %DetoxifySh.WebhookEvent{} = event} -> …
        {:error, %DetoxifySh.Error{code: "invalid_webhook"}} -> send_resp(conn, 400, "")
      end
  """
  alias DetoxifySh.{Client, Error, WebhookEvent}

  # How far a delivery's timestamp may be from now unless told otherwise, in seconds.
  @default_tolerance 300

  # The code points the API treats as whitespace when it cleans a text: JavaScript's, listed
  # here and not left to String.trim/1 or \s, whose sets differ, so that it is the same list
  # every client carries.
  @whitespace [
    0x09,
    0x0A,
    0x0B,
    0x0C,
    0x0D,
    0x20,
    0xA0,
    0x1680,
    0x2000,
    0x2001,
    0x2002,
    0x2003,
    0x2004,
    0x2005,
    0x2006,
    0x2007,
    0x2008,
    0x2009,
    0x200A,
    0x2028,
    0x2029,
    0x202F,
    0x205F,
    0x3000,
    0xFEFF
  ]

  # The model that scores a request naming none.
  @original_model "original"

  @typedoc """
  A request's headers: a list of `{name, value}`, as `Plug.Conn`'s `req_headers` is, or a map
  of name to value. A value may also be a list of values, of which the first is read.
  """
  @type headers ::
          [{String.t(), String.t() | [String.t()]}]
          | %{optional(String.t()) => String.t() | [String.t()]}

  @doc """
  The id the result of scoring `text` with `model` has: what `DetoxifySh.submit/4` answers
  with for them, computed here without a request. With it you can tell which text a webhook's
  delivery is about without keeping the ids you were given.

  It is the SHA-256, in hex, of the model's name, a zero byte and the text as the API cleans
  it. No model named is the default model (`"original"`).
  """
  @spec result_id(String.t(), String.t() | nil) :: String.t()
  def result_id(text, model \\ nil)

  def result_id(text, model) when is_binary(text) and (is_binary(model) or is_nil(model)) do
    unless String.valid?(text) do
      raise ArgumentError, "the text must be a UTF-8 string"
    end

    data = [model || @original_model, 0, cleaned(text, "", false)]
    Base.encode16(:crypto.hash(:sha256, data), case: :lower)
  end

  def result_id(text, model) do
    raise ArgumentError,
          "result_id/2 takes the text, as a string, and a model's name or nil, got: " <>
            inspect(if(is_binary(text), do: model, else: text))
  end

  # A text as the API cleans it before it measures, scores or names it: no whitespace at
  # either end, and each run of whitespace inside as one space. `pending?` says a run of
  # whitespace has been passed since the last character kept.
  defp cleaned(<<point::utf8, rest::binary>>, out, _pending?) when point in @whitespace,
    do: cleaned(rest, out, out != "")

  defp cleaned(<<point::utf8, rest::binary>>, out, true),
    do: cleaned(rest, <<out::binary, 0x20, point::utf8>>, false)

  defp cleaned(<<point::utf8, rest::binary>>, out, false),
    do: cleaned(rest, <<out::binary, point::utf8>>, false)

  defp cleaned(<<>>, out, _pending?), do: out

  @doc """
  Checks that a request to your webhook came from us, and returns what it says.

  `secret` is the webhook's secret (`whsec_…`), as the console showed it. `headers` are the
  request's: a list of `{name, value}` (`conn.req_headers`) or a map. `body` is the request's
  body exactly as it arrived, before any JSON parsing: a body parsed and written out again is
  not the body that was signed.

  Returns `{:ok, %DetoxifySh.WebhookEvent{}}`, or `{:error, %DetoxifySh.Error{}}` with the
  code `"invalid_webhook"` if the signature is not ours, the delivery is older than the
  tolerance (someone sending an old one again), or the body is not an event. Answer those
  with a 400, and an event with a 2xx. The error's message says which check failed, and never
  holds the secret. With no secret to check against, the error's code is
  `"invalid_configuration"`.

  Options:

    * `:tolerance` - how far the delivery's timestamp may be from now, in seconds.
      Default 300.
    * `:now` - the present time, in seconds since 1970. For tests; the default is the clock.
  """
  @spec verify(String.t(), headers(), binary(), keyword()) ::
          {:ok, WebhookEvent.t()} | {:error, Error.t()}
  def verify(secret, headers, body, options \\ []) do
    options = Keyword.validate!(options, [:tolerance, :now])
    tolerance = options[:tolerance] || @default_tolerance
    now = options[:now] || System.os_time(:second)

    unless is_number(tolerance) and tolerance >= 0 do
      raise ArgumentError, ":tolerance must be seconds, 0 or more, got: #{inspect(tolerance)}"
    end

    unless is_number(now) do
      raise ArgumentError, ":now must be seconds since 1970, got: #{inspect(now)}"
    end

    unless is_binary(body) do
      raise ArgumentError, "the body must be the request's body as it arrived, a binary"
    end

    id = header(headers, "webhook-id")
    timestamp = header(headers, "webhook-timestamp")
    signature = header(headers, "webhook-signature")

    cond do
      not is_binary(secret) or secret == "" ->
        {:error, Error.configuration("verify/4 needs the webhook's secret (whsec_…).")}

      is_nil(id) or is_nil(timestamp) or is_nil(signature) ->
        invalid("a webhook-id, webhook-timestamp or webhook-signature header is missing")

      not digits?(timestamp) ->
        invalid("its timestamp is not a whole number")

      abs(now - String.to_integer(timestamp)) > tolerance ->
        invalid("its timestamp is too far from now")

      true ->
        expected =
          "v1=" <>
            Base.encode16(:crypto.mac(:hmac, :sha256, secret, [id, ?., timestamp, ?., body]),
              case: :lower
            )

        case signed(String.split(signature, " "), expected) do
          :unversioned -> invalid("its signature header has no v1 signature")
          false -> invalid("its signature does not match")
          true -> event(body)
        end
    end
  end

  @doc "Like `verify/4`, but returns the event and raises the error."
  @spec verify!(String.t(), headers(), binary(), keyword()) :: WebhookEvent.t()
  def verify!(secret, headers, body, options \\ []) do
    case verify(secret, headers, body, options) do
      {:ok, event} -> event
      {:error, error} -> raise error
    end
  end

  defp invalid(message) do
    {:error,
     Error.local("invalid_webhook", "This is not a genuine webhook delivery: #{message}.")}
  end

  # A header's value by its name, whatever the name's case; the first of several.
  defp header(headers, name) when is_map(headers) or is_list(headers) do
    Enum.find_value(headers, fn
      {given, value} when is_binary(given) ->
        if String.downcase(given, :ascii) == name, do: one(value)

      _ ->
        nil
    end)
  end

  defp header(headers, _name) do
    raise ArgumentError,
          "the headers must be a list of {name, value} or a map, got: #{inspect(headers)}"
  end

  defp one(value) when is_binary(value), do: value
  defp one([value | _]) when is_binary(value), do: value
  defp one(_value), do: nil

  # Decimal digits and nothing else, at least one.
  defp digits?(<<>>), do: false
  defp digits?(text), do: for(<<byte <- text>>, byte not in ?0..?9, do: byte) == []

  # Whether any `v1=` entry is the expected signature, or `:unversioned` when there is none.
  # Every entry is compared, and each in constant time, so the time taken says nothing of
  # which entry matched or where one differed. (An entry of another length cannot match, and
  # its length is no secret.)
  defp signed(entries, expected) do
    Enum.reduce(entries, :unversioned, fn
      "v1=" <> _ = entry, genuine ->
        same =
          byte_size(entry) == byte_size(expected) and :crypto.hash_equals(entry, expected)

        same or genuine == true

      _entry, genuine ->
        genuine
    end)
  end

  # Only a genuine delivery's body is parsed.
  defp event(body) do
    case Jason.decode(body) do
      {:ok,
       %{
         "id" => id,
         "type" => type,
         "created" => created,
         "environment" => environment,
         "result_id" => result_id
       } = json}
      when is_binary(id) and is_binary(type) and is_binary(created) and is_binary(environment) and
             is_binary(result_id) ->
        {:ok,
         %WebhookEvent{
           id: id,
           type: type,
           created: created,
           environment: environment,
           result_id: result_id,
           result: result(json["result"]),
           error: error(json["error"])
         }}

      _ ->
        invalid("its body is not an event")
    end
  end

  defp result(json) do
    case Client.read_result(json) do
      {:ok, result} -> result
      :error -> nil
    end
  end

  defp error(%{"code" => code, "message" => message}) when is_binary(code) and is_binary(message),
    do: %{code: code, message: message}

  defp error(_json), do: nil
end
