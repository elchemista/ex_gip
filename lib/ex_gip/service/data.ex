defmodule ExGIP.Service.Data do
  @moduledoc false

  alias ExGIP.Wire

  @spec fields!(map() | keyword(), [atom()]) :: map()
  def fields!(fields, allowed) when is_list(fields) do
    unless Keyword.keyword?(fields), do: raise(ArgumentError, "expected a keyword list")

    fields |> Keyword.validate!(allowed) |> Map.new() |> check_length!(length(fields))
  end

  def fields!(%{} = fields, allowed) when not is_struct(fields) do
    names = Map.new(allowed, &{Atom.to_string(&1), &1})

    fields
    |> Map.new(fn {key, value} -> {field_key!(names, key), value} end)
    |> check_length!(map_size(fields))
  end

  def fields!(_, _), do: raise(ArgumentError, "expected a configuration object or keyword list")

  @spec object!(term()) :: ExGIP.document()
  def object!(value) do
    with true <- json?(value),
         {:ok, _bytes, map} <- Wire.encode_object(value) do
      map
    else
      _ -> raise ArgumentError, "expected a JSON object with unique keys"
    end
  end

  @spec enum!(term(), [atom()], String.t()) :: atom()
  def enum!(value, allowed, field) do
    Enum.find(allowed, &(value == &1 or value == Atom.to_string(&1))) ||
      raise ArgumentError, "invalid #{field}"
  end

  @spec string!(term(), String.t()) :: String.t()
  def string!(value, field) do
    if is_binary(value) and String.valid?(value) and String.trim(value) != "",
      do: value,
      else: raise(ArgumentError, "#{field} must be a non-empty UTF-8 string")
  end

  @spec strings!(term(), String.t()) :: [String.t()]
  def strings!(values, field) do
    if proper_list?(values) and Enum.uniq(values) == values,
      do: Enum.map(values, &string!(&1, field)),
      else: raise(ArgumentError, "#{field} must contain distinct non-empty strings")
  end

  @spec proper_list?(term()) :: boolean()
  def proper_list?([_ | tail]), do: proper_list?(tail)
  def proper_list?(list), do: list == []

  defp check_length!(fields, size) when map_size(fields) == size, do: fields
  defp check_length!(_, _), do: raise(ArgumentError, "duplicate definition field")

  defp field_key!(names, key) when is_atom(key), do: field_key!(names, Atom.to_string(key))

  defp field_key!(names, key) do
    Map.get(names, key) || raise ArgumentError, "unknown definition field"
  end

  defp json?(%{} = value) when not is_struct(value) do
    Enum.all?(value, fn {key, child} ->
      (is_binary(key) or is_atom(key)) and json?(child)
    end)
  end

  defp json?([head | tail]), do: json?(head) and is_list(tail) and json?(tail)
  defp json?([]), do: true

  defp json?(value) do
    is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value)
  end
end
