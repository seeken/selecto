defmodule Selecto.Telemetry.TraceContext do
  @moduledoc "W3C context carriers. Context and tracestate are never telemetry attributes."
  import Bitwise

  def current, do: Process.get(__MODULE__)

  def with_context(context, fun) do
    previous = current()
    Process.put(__MODULE__, context)

    try do
      fun.()
    after
      if previous, do: Process.put(__MODULE__, previous), else: Process.delete(__MODULE__)
    end
  end

  def extract(carrier) when is_map(carrier) or is_list(carrier) do
    parents =
      for {key, value} <- carrier, String.downcase(to_string(key)) == "traceparent", do: value

    states =
      for {key, value} <- carrier, String.downcase(to_string(key)) == "tracestate", do: value

    case parents do
      [parent] when is_binary(parent) -> parse(parent, states)
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  def extract(_), do: nil

  defp parse(parent, states) do
    case Regex.run(~r/\A([0-9a-f]{2})-([0-9a-f]{32})-([0-9a-f]{16})-([0-9a-f]{2})(.*)\z/, parent) do
      [_, version, trace, span, flags, extra] ->
        valid_extra =
          if version == "00",
            do: extra == "",
            else: extra == "" or (String.starts_with?(extra, "-") and byte_size(extra) > 1)

        if version != "ff" and valid_extra and trace != String.duplicate("0", 32) and
             span != String.duplicate("0", 16) do
          %{
            trace_id: trace,
            span_id: span,
            sampled: (String.to_integer(flags, 16) &&& 1) == 1,
            tracestate: state(states)
          }
        end

      _ ->
        nil
    end
  end

  defp state([]), do: nil

  defp state(values) do
    if Enum.all?(values, &is_binary/1), do: valid_state(values)
  end

  defp valid_state(values) do
    value = Enum.join(values, ",")
    entries = String.split(value, ",") |> Enum.map(&String.trim/1)
    pairs = Enum.map(entries, &String.split(&1, "=", parts: 2))

    valid =
      byte_size(value) <= 512 and length(entries) <= 32 and
        Enum.all?(pairs, fn
          [key, val] ->
            Regex.match?(
              ~r/\A(?:[a-z][a-z0-9_*\/-]{0,255}|[a-z0-9][a-z0-9_*\/-]{0,240}@[a-z][a-z0-9_*\/-]{0,13})\z/,
              key
            ) and
              byte_size(val) in 1..256 and
              Regex.match?(
                ~r/\A[\x20-\x2b\x2d-\x3c\x3e-\x7e]*[\x21-\x2b\x2d-\x3c\x3e-\x7e]\z/,
                val
              )

          _ ->
            false
        end) and length(Enum.uniq_by(pairs, &hd/1)) == length(pairs)

    if valid, do: Enum.join(entries, ",")
  end

  def child(parent \\ current(), sampled \\ true) do
    %{
      trace_id: if(parent, do: parent.trace_id, else: id(16)),
      span_id: id(8),
      sampled: if(parent, do: parent.sampled, else: sampled),
      tracestate: if(parent, do: parent.tracestate)
    }
  end

  def inject(carrier \\ %{}, context \\ current()) do
    carrier = if is_map(carrier) or is_list(carrier), do: carrier, else: %{}

    clean =
      Enum.reject(carrier, fn {k, _} ->
        String.downcase(to_string(k)) in ["traceparent", "tracestate", "baggage"]
      end)
      |> Map.new()

    if context do
      clean =
        Map.put(
          clean,
          "traceparent",
          "00-#{context.trace_id}-#{context.span_id}-#{if context.sampled, do: "01", else: "00"}"
        )

      if context.tracestate, do: Map.put(clean, "tracestate", context.tracestate), else: clean
    else
      clean
    end
  end

  def inject_mcp(params, context \\ current()),
    do: Map.put(params, "_meta", inject(Map.get(params, "_meta", %{}), context))

  def ids(nil), do: nil
  def ids(ctx), do: Map.take(ctx, [:trace_id, :span_id])
  def id(n), do: :crypto.strong_rand_bytes(n) |> Base.encode16(case: :lower)
end
