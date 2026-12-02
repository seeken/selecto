defmodule Selecto.Rule.Identity do
  @moduledoc false

  # Native atoms are authoring aliases for portable, non-empty string IDs.
  def normalize(id) when is_binary(id) and byte_size(id) > 0, do: id
  def normalize(id) when is_atom(id) and id not in [nil, true, false], do: Atom.to_string(id)
  def normalize(_), do: nil

  def entry(spec, alias? \\ false) do
    id = Map.get(spec, :id, Map.get(spec, "id"))
    name = Map.get(spec, :name, Map.get(spec, "name"))
    normalize(if alias? and is_nil(id), do: name, else: id)
  end
end
