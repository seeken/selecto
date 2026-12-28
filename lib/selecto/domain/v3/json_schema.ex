defmodule Selecto.Domain.V3.JSONSchema do
  @moduledoc """
  Draft 2020-12 JSON Schema evaluator for Domain v3 and companion schemas.

  Zero external Hex dependencies; validates the keyword subset used by
  `domain.v3.schema.json`, `data-rules-contract.v1.schema.json`,
  `data-rules-field.v1.schema.json`, `explorer-settings.v1.schema.json`,
  `remote-lookup-request.v1.schema.json`, and `remote-lookup-success.v1.schema.json`.
  Unknown schema keywords fail closed rather than being ignored.
  """

  alias Selecto.Domain.V3.Decode

  @schema_dir Path.expand("../../../../priv/schemas/domain-v3", __DIR__)
  @schema_files [
    "domain.v3.schema.json",
    "data-rules-contract.v1.schema.json",
    "data-rules-field.v1.schema.json",
    "explorer-settings.v1.schema.json",
    "remote-lookup-request.v1.schema.json",
    "remote-lookup-success.v1.schema.json",
    "remote-query-success.v1.schema.json"
  ]

  for file <- @schema_files do
    @external_resource Path.join(@schema_dir, file)
  end

  @loaded_schemas (for file <- @schema_files, reduce: %{} do
                     acc ->
                       doc =
                         @schema_dir
                         |> Path.join(file)
                         |> File.read!()
                         |> Jason.decode!()

                       acc = Map.put(acc, file, doc)

                       case doc do
                         %{"$id" => id} when is_binary(id) and id != "" ->
                           acc
                           |> Map.put(id, doc)
                           |> Map.put(Path.basename(id), doc)

                         _ ->
                           acc
                       end
                   end)

  @annotations MapSet.new([
                 "$schema",
                 "$id",
                 "$defs",
                 "$comment",
                 "title",
                 "description",
                 "default",
                 "examples",
                 "format",
                 "deprecated",
                 "readOnly",
                 "writeOnly"
               ])

  @assertions MapSet.new([
                "$ref",
                "type",
                "const",
                "enum",
                "properties",
                "required",
                "additionalProperties",
                "propertyNames",
                "minProperties",
                "maxProperties",
                "dependentRequired",
                "items",
                "prefixItems",
                "minItems",
                "maxItems",
                "uniqueItems",
                "contains",
                "minLength",
                "maxLength",
                "pattern",
                "minimum",
                "maximum",
                "allOf",
                "anyOf",
                "oneOf",
                "not",
                "if",
                "then",
                "else"
              ])

  @type finding :: %{code: String.t(), pointer: String.t(), message: String.t()}

  @doc "Returns the compiled schema document for a vendored schema name."
  @spec schema(String.t()) :: map() | nil
  def schema(name), do: Map.get(@loaded_schemas, Path.basename(name))

  @doc """
  Validates a decoded JSON value against one of the vendored schemas.
  Returns `:ok` or `{:error, %{code: code, pointer: pointer, message: message}}`.
  """
  @spec validate(String.t(), term()) :: :ok | {:error, finding()}
  def validate(schema_name, value) do
    case Map.get(@loaded_schemas, Path.basename(schema_name)) do
      nil ->
        {:error, err("invalid_domain", "", "schema #{schema_name} is not registered")}

      doc ->
        validate_node(doc, doc, value, "")
    end
  end

  defp validate_node(true, _root, _value, _ptr), do: :ok

  defp validate_node(false, _root, _value, ptr) do
    {:error, err("unknown_domain_key", ptr, "the format has no such key")}
  end

  defp validate_node(schema, root, value, ptr) when is_map(schema) do
    keys = schema |> Map.keys() |> Enum.sort()

    case Enum.find(keys, fn k ->
           not MapSet.member?(@annotations, k) and not MapSet.member?(@assertions, k)
         end) do
      nil ->
        with :ok <- check_ref(schema, root, value, ptr) do
          check_keywords(keys, schema, root, value, ptr)
        end

      unknown ->
        {:error, err("invalid_domain", ptr, "unsupported schema keyword \"#{unknown}\"")}
    end
  end

  defp validate_node(_schema, _root, _value, ptr) do
    {:error, err("invalid_domain", ptr, "schema must be an object or boolean")}
  end

  defp check_ref(%{"$ref" => ref}, root, value, ptr) do
    with {:ok, target, target_root} <- resolve_ref(ref, root, ptr) do
      validate_node(target, target_root, value, ptr)
    end
  end

  defp check_ref(_schema, _root, _value, _ptr), do: :ok

  defp resolve_ref(ref, root, ptr) when is_binary(ref) and ref != "" do
    {file, fragment} =
      case String.split(ref, "#", parts: 2) do
        [f, frag] -> {f, frag}
        [f] -> {f, ""}
      end

    doc_result =
      if file == "" do
        {:ok, root}
      else
        case Map.get(@loaded_schemas, Path.basename(file)) do
          nil -> {:error, err("invalid_domain", ptr, "$ref #{ref} names an unregistered schema")}
          found -> {:ok, found}
        end
      end

    with {:ok, doc} <- doc_result do
      if fragment == "" do
        {:ok, doc, doc}
      else
        resolve_fragment(fragment, doc, ref, ptr)
      end
    end
  end

  defp resolve_ref(_ref, _root, ptr) do
    {:error, err("invalid_domain", ptr, "$ref must be a nonempty string")}
  end

  defp resolve_fragment("/" <> rest, doc, ref, ptr) do
    tokens =
      rest
      |> String.split("/")
      |> Enum.map(fn tok -> tok |> String.replace("~1", "/") |> String.replace("~0", "~") end)

    Enum.reduce_while(tokens, {:ok, doc}, fn tok, {:ok, current} ->
      if is_map(current) and Map.has_key?(current, tok) do
        {:cont, {:ok, Map.get(current, tok)}}
      else
        {:halt, {:error, err("invalid_domain", ptr, "$ref #{ref} does not resolve")}}
      end
    end)
    |> case do
      {:ok, target} -> {:ok, target, doc}
      error -> error
    end
  end

  defp resolve_fragment(_fragment, _doc, ref, ptr) do
    {:error, err("invalid_domain", ptr, "$ref #{ref} must use a JSON pointer")}
  end

  defp check_keywords([], _schema, _root, _value, _ptr), do: :ok

  defp check_keywords([key | rest], schema, root, value, ptr) do
    case check_keyword(key, schema, root, value, ptr) do
      :ok -> check_keywords(rest, schema, root, value, ptr)
      error -> error
    end
  end

  defp check_keyword("type", schema, _root, value, ptr),
    do: check_type(schema["type"], value, ptr)

  defp check_keyword("const", schema, _root, value, ptr) do
    if Decode.json_equal?(schema["const"], value) do
      :ok
    else
      {:error, err("invalid_domain", ptr, "value does not match const")}
    end
  end

  defp check_keyword("enum", schema, _root, value, ptr) do
    case schema["enum"] do
      options when is_list(options) ->
        if Enum.any?(options, &Decode.json_equal?(&1, value)) do
          :ok
        else
          {:error, err("invalid_domain", ptr, "value is not one of the allowed values")}
        end

      _ ->
        {:error, err("invalid_domain", ptr, "enum must be a list")}
    end
  end

  defp check_keyword(key, schema, root, value, ptr)
       when key in [
              "properties",
              "required",
              "additionalProperties",
              "propertyNames",
              "minProperties",
              "maxProperties",
              "dependentRequired"
            ] do
    if is_map(value) and not is_struct(value) do
      check_object_keyword(key, schema, root, value, ptr)
    else
      :ok
    end
  end

  defp check_keyword(key, schema, root, value, ptr)
       when key in ["items", "prefixItems", "minItems", "maxItems", "uniqueItems", "contains"] do
    if is_list(value) do
      check_array_keyword(key, schema, root, value, ptr)
    else
      :ok
    end
  end

  defp check_keyword(key, schema, _root, value, ptr)
       when key in ["minLength", "maxLength", "pattern"] do
    if is_binary(value) do
      check_string_keyword(key, schema[key], value, ptr)
    else
      :ok
    end
  end

  defp check_keyword(key, schema, _root, value, ptr) when key in ["minimum", "maximum"] do
    if Decode.json_number?(value) do
      check_bound(key, schema[key], value, ptr)
    else
      :ok
    end
  end

  defp check_keyword(key, schema, root, value, ptr) when key in ["allOf", "anyOf", "oneOf"] do
    check_combination(key, schema[key], root, value, ptr)
  end

  defp check_keyword("not", schema, root, value, ptr) do
    case validate_node(schema["not"], root, value, ptr) do
      :ok -> {:error, err("invalid_domain", ptr, "value must not match the excluded schema")}
      {:error, _} -> :ok
    end
  end

  defp check_keyword("if", schema, root, value, ptr) do
    case validate_node(schema["if"], root, value, ptr) do
      :ok ->
        if Map.has_key?(schema, "then"),
          do: validate_node(schema["then"], root, value, ptr),
          else: :ok

      {:error, _} ->
        if Map.has_key?(schema, "else"),
          do: validate_node(schema["else"], root, value, ptr),
          else: :ok
    end
  end

  defp check_keyword(_other, _schema, _root, _value, _ptr), do: :ok

  # ------------------------------------------------------------------ Type

  defp check_type(raw, value, ptr) do
    names = if is_list(raw), do: raw, else: [raw]

    if Enum.any?(names, &has_type?(&1, value)) do
      :ok
    else
      {:error, err("invalid_domain", ptr, "value must be of type #{Enum.join(names, " or ")}")}
    end
  end

  defp has_type?("object", v), do: is_map(v) and not is_struct(v)
  defp has_type?("array", v), do: is_list(v)
  defp has_type?("boolean", v), do: is_boolean(v)
  defp has_type?("null", v), do: is_nil(v)
  defp has_type?("string", v), do: is_binary(v)

  defp has_type?("number", v) do
    is_integer(v) or is_float(v) or Decode.json_number?(v)
  end

  defp has_type?("integer", v) do
    cond do
      is_integer(v) ->
        true

      is_float(v) ->
        trunc(v) == v

      Decode.json_number?(v) ->
        case Decode.exact_rat(v) do
          {_num, 1} -> true
          _ -> false
        end

      true ->
        false
    end
  end

  defp has_type?(_, _), do: false

  # ------------------------------------------------------------------ Object Keywords

  defp check_object_keyword("properties", schema, root, object, ptr) do
    props = schema["properties"]

    props
    |> Map.keys()
    |> Enum.sort()
    |> Enum.reduce_while(:ok, fn name, :ok ->
      if Map.has_key?(object, name) do
        case validate_node(
               props[name],
               root,
               object[name],
               ptr <> "/" <> Decode.escape_pointer(name)
             ) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      else
        {:cont, :ok}
      end
    end)
  end

  defp check_object_keyword("required", schema, _root, object, ptr) do
    Enum.reduce_while(schema["required"], :ok, fn name, :ok ->
      if Map.has_key?(object, name) do
        {:cont, :ok}
      else
        {:halt, {:error, err("invalid_domain", ptr, "missing required property \"#{name}\"")}}
      end
    end)
  end

  defp check_object_keyword("additionalProperties", schema, root, object, ptr) do
    props = if is_map(schema["properties"]), do: schema["properties"], else: %{}
    add = schema["additionalProperties"]

    object
    |> Map.keys()
    |> Enum.sort()
    |> Enum.reduce_while(:ok, fn name, :ok ->
      if Map.has_key?(props, name) do
        {:cont, :ok}
      else
        sub_ptr = ptr <> "/" <> Decode.escape_pointer(name)

        case validate_node(add, root, object[name], sub_ptr) do
          :ok -> {:cont, :ok}
          error -> {:halt, error}
        end
      end
    end)
  end

  defp check_object_keyword("propertyNames", schema, root, object, ptr) do
    prop_schema = schema["propertyNames"]

    object
    |> Map.keys()
    |> Enum.sort()
    |> Enum.reduce_while(:ok, fn name, :ok ->
      case validate_node(prop_schema, root, name, ptr <> "/" <> Decode.escape_pointer(name)) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp check_object_keyword("minProperties", schema, _root, object, ptr) do
    limit = schema["minProperties"]
    n = map_size(object)

    if n < limit do
      {:error,
       err("invalid_domain", ptr, "object has #{n} properties, violating minProperties #{limit}")}
    else
      :ok
    end
  end

  defp check_object_keyword("maxProperties", schema, _root, object, ptr) do
    limit = schema["maxProperties"]
    n = map_size(object)

    if n > limit do
      {:error,
       err("invalid_domain", ptr, "object has #{n} properties, violating maxProperties #{limit}")}
    else
      :ok
    end
  end

  defp check_object_keyword("dependentRequired", schema, _root, object, ptr) do
    rules = schema["dependentRequired"]

    rules
    |> Map.keys()
    |> Enum.sort()
    |> Enum.reduce_while(:ok, fn name, :ok ->
      if Map.has_key?(object, name) do
        missing = Enum.find(rules[name], fn other -> not Map.has_key?(object, other) end)

        if missing do
          {:halt,
           {:error, err("invalid_domain", ptr, "property \"#{name}\" requires \"#{missing}\"")}}
        else
          {:cont, :ok}
        end
      else
        {:cont, :ok}
      end
    end)
  end

  # ------------------------------------------------------------------ Array Keywords

  defp check_array_keyword("prefixItems", schema, root, array, ptr) do
    prefix = schema["prefixItems"]

    prefix
    |> Enum.zip(array)
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {{sub_schema, item}, idx}, :ok ->
      case validate_node(sub_schema, root, item, "#{ptr}/#{idx}") do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp check_array_keyword("items", schema, root, array, ptr) do
    start =
      case schema["prefixItems"] do
        list when is_list(list) -> length(list)
        _ -> 0
      end

    item_schema = schema["items"]

    array
    |> Enum.with_index()
    |> Enum.drop(start)
    |> Enum.reduce_while(:ok, fn {item, idx}, :ok ->
      case validate_node(item_schema, root, item, "#{ptr}/#{idx}") do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp check_array_keyword("minItems", schema, _root, array, ptr) do
    limit = schema["minItems"]
    n = length(array)

    if n < limit do
      {:error, err("invalid_domain", ptr, "list has #{n} items, violating minItems #{limit}")}
    else
      :ok
    end
  end

  defp check_array_keyword("maxItems", schema, _root, array, ptr) do
    limit = schema["maxItems"]
    n = length(array)

    if n > limit do
      {:error, err("invalid_domain", ptr, "list has #{n} items, violating maxItems #{limit}")}
    else
      :ok
    end
  end

  defp check_array_keyword("uniqueItems", %{"uniqueItems" => true}, _root, array, ptr) do
    indexed = Enum.with_index(array)
    check_unique_items(indexed, ptr)
  end

  defp check_array_keyword("uniqueItems", _schema, _root, _array, _ptr), do: :ok

  defp check_array_keyword("contains", schema, root, array, ptr) do
    if Enum.any?(array, fn item -> validate_node(schema["contains"], root, item, ptr) == :ok end) do
      :ok
    else
      {:error, err("invalid_domain", ptr, "no item matches the contains schema")}
    end
  end

  defp check_unique_items([], _ptr), do: :ok

  defp check_unique_items([{item, i} | rest], ptr) do
    case Enum.find(rest, fn {other, _j} -> Decode.json_equal?(item, other) end) do
      {_other, j} -> {:error, err("invalid_domain", ptr, "items #{i} and #{j} are duplicates")}
      nil -> check_unique_items(rest, ptr)
    end
  end

  # ------------------------------------------------------------------ String & Number Keywords

  defp check_string_keyword("minLength", limit, text, ptr) do
    len = String.length(text)

    if len < limit do
      {:error, err("invalid_domain", ptr, "string length #{len} violates minLength #{limit}")}
    else
      :ok
    end
  end

  defp check_string_keyword("maxLength", limit, text, ptr) do
    len = String.length(text)

    if len > limit do
      {:error, err("invalid_domain", ptr, "string length #{len} violates maxLength #{limit}")}
    else
      :ok
    end
  end

  defp check_string_keyword("pattern", raw, text, ptr) do
    src =
      raw
      |> String.replace(~r/\$\z/, "\\z")
      |> String.replace(~r/\A\^/, "\\A")

    case Regex.compile(src, "u") do
      {:ok, re} ->
        if Regex.match?(re, text) do
          :ok
        else
          {:error,
           err("invalid_domain", ptr, "string \"#{text}\" does not match pattern \"#{raw}\"")}
        end

      {:error, _} ->
        {:error, err("invalid_domain", ptr, "unsupported pattern #{raw}")}
    end
  end

  defp check_bound(key, raw_limit, value, ptr) do
    case {Decode.exact_rat(raw_limit), Decode.exact_rat(value)} do
      {limit, actual} when not is_nil(limit) and not is_nil(actual) ->
        cmp = Decode.rat_compare(actual, limit)

        if (key == "minimum" and cmp == :lt) or (key == "maximum" and cmp == :gt) do
          {:error, err("invalid_domain", ptr, "number violates #{key}")}
        else
          :ok
        end

      _ ->
        {:error, err("invalid_domain", ptr, "number is not representable")}
    end
  end

  # ------------------------------------------------------------------ Combination Keywords

  defp check_combination("allOf", options, root, value, ptr) do
    Enum.reduce_while(options, :ok, fn opt, :ok ->
      case validate_node(opt, root, value, ptr) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp check_combination("anyOf", options, root, value, ptr) do
    {matched?, first_err} =
      Enum.reduce_while(options, {false, nil}, fn opt, {_, first} ->
        case validate_node(opt, root, value, ptr) do
          :ok -> {:halt, {true, first}}
          {:error, e} -> {:cont, {false, first || e}}
        end
      end)

    if matched? do
      :ok
    else
      msg = if first_err, do: first_err.message, else: "no option matched"
      {:error, err("invalid_domain", ptr, "value matches none of anyOf (#{msg})")}
    end
  end

  defp check_combination("oneOf", options, root, value, ptr) do
    {matches, first_err} =
      Enum.reduce(options, {0, nil}, fn opt, {count, first} ->
        case validate_node(opt, root, value, ptr) do
          :ok -> {count + 1, first}
          {:error, e} -> {count, first || e}
        end
      end)

    cond do
      matches == 1 ->
        :ok

      matches == 0 ->
        msg = if first_err, do: first_err.message, else: "no option matched"
        {:error, err("invalid_domain", ptr, "value matches none of oneOf (#{msg})")}

      true ->
        {:error, err("invalid_domain", ptr, "value matches #{matches} oneOf alternatives")}
    end
  end

  defp err(code, pointer, message), do: %{code: code, pointer: pointer, message: message}
end
