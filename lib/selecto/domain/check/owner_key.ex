defmodule Selecto.Domain.Check.OwnerKey do
  @moduledoc false
  # Owned rows without a tenant column are their parent's by the key alone. `key_compare`
  # on the association says how the two columns of a text key compare.

  # The declared types whose values are the same in every column of the type, and first the
  # integers, which are of one kind. Any other type is a text, or may be one. The lists are
  # the same in every runtime.
  @integers ~w(id integer int int2 int4 int8 bigint smallint tinyint mediumint serial bigserial smallserial)
  @plain ("decimal,numeric,number,float,float4,float8,double,double precision,real,money,boolean,bool,bit," <>
            "date,time,timetz,time_usec,datetime,timestamp,timestamptz,timestamp with time zone,timestamp without time zone," <>
            "time with time zone,time without time zone,year,interval,naive_datetime,naive_datetime_usec,utc_datetime," <>
            "utc_datetime_usec,epoch_datetime,json,jsonb,map,object,array,binary,varbinary,bytes,bytea,blob,tinyblob," <>
            "mediumblob,longblob,uuid,binary_id,uniqueidentifier")
         |> String.split(",")

  @doc false
  # What is wrong with the key of an association to such rows: `{code, advice, suggestion}`.
  @spec problem({String.t(), map()}, {String.t(), map()}, map()) ::
          {atom(), String.t(), String.t()} | nil
  def problem({from, parent}, {to, child}, association) do
    pairs =
      for {left, right} <- [
            {"owner_key", "related_key"},
            {"source_scope_key", "target_scope_key"}
          ],
          is_binary(association[left]) and is_binary(association[right]) do
        {left, right} = {association[left], association[right]}
        {left, right, kind(parent, left), kind(child, right)}
      end

    case Enum.find(pairs, fn {_left, _right, one, other} -> one != other end) do
      {left, right, _one, _other} ->
        {:owner_key_types_differ,
         "#{from}.#{left} and #{to}.#{right} say whose the rows of #{to} are, and they are not of one kind.",
         "Give both columns the same type, or declare tenant_field on the owned rows."}

      nil ->
        # Another word than "same" is refused already.
        if Enum.any?(pairs, &(elem(&1, 2) == "text")) and
             not Map.has_key?(association, "key_compare") do
          {:owner_key_compare_undeclared,
           "Only a text key says whose the rows of #{to} are, and the domain does not say how its two columns compare.",
           "Write \"key_compare\": \"same\" on the association if both columns compare text in the same way, " <>
             "or declare tenant_field on the owned rows. A write relationship without an association " <>
             "needs one of its name for that."}
        end
    end
  end

  # All integers are of one kind and so are all texts; any other type is its own.
  defp kind(relation, column) do
    case relation do
      %{"columns" => %{^column => %{"type" => type}}} -> type_kind(type)
      _unknown -> "text"
    end
  end

  defp type_kind(nil), do: "text"
  defp type_kind("Elixir.Ecto.UUID"), do: "uuid"
  defp type_kind({:parameterized, _type}), do: "text"
  defp type_kind({:parameterized, _type, _params}), do: "text"

  defp type_kind(type) when is_binary(type) do
    name =
      type
      |> String.downcase()
      |> String.replace(~r/\s+(?:unsigned|zerofill)\b/, "")
      |> String.replace(~r/\s+(?:character\s+set|charset|collate)\s.*$/s, "")
      |> String.replace(~r/\s*\(.*$/s, "")
      |> String.split()
      |> Enum.join(" ")

    cond do
      name in @integers -> "integer"
      name in @plain -> name
      true -> "text"
    end
  end

  defp type_kind(list_or_map), do: inspect(list_or_map)
end
