defmodule SymphonyElixir.Dotenv do
  @moduledoc false

  @spec load_for_workflow(Path.t()) :: :ok | {:error, term()}
  def load_for_workflow(workflow_path) when is_binary(workflow_path) do
    workflow_path
    |> env_file_path()
    |> load_file()
  end

  @spec env_file_path(Path.t()) :: Path.t()
  def env_file_path(workflow_path) when is_binary(workflow_path) do
    Path.join(Path.dirname(workflow_path), ".env")
  end

  defp load_file(path) when is_binary(path) do
    case File.read(path) do
      {:ok, content} ->
        content
        |> String.split(~r/\R/, trim: false)
        |> Enum.reduce_while(:ok, &load_line(&1, &2, path))

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        {:error, {:dotenv_read_error, path, reason}}
    end
  end

  defp load_line(line, :ok, path) do
    case parse_line(line) do
      :skip ->
        {:cont, :ok}

      {:ok, key, value} ->
        maybe_put_env(key, value)
        {:cont, :ok}

      {:error, reason} ->
        {:halt, {:error, {:dotenv_parse_error, path, reason}}}
    end
  end

  defp parse_line(line) when is_binary(line) do
    trimmed = String.trim(line)

    cond do
      trimmed == "" ->
        :skip

      String.starts_with?(trimmed, "#") ->
        :skip

      true ->
        parse_assignment(trimmed)
    end
  end

  defp parse_assignment("export " <> rest), do: parse_assignment(String.trim_leading(rest))

  defp parse_assignment(line) do
    case String.split(line, "=", parts: 2) do
      [raw_key, raw_value] ->
        key = String.trim(raw_key)

        if valid_key?(key) do
          {:ok, key, parse_value(String.trim(raw_value))}
        else
          {:error, {:invalid_key, key}}
        end

      _ ->
        {:error, {:invalid_line, line}}
    end
  end

  defp parse_value("\"" <> rest) do
    rest
    |> strip_trailing_quote("\"")
    |> String.replace("\\n", "\n")
    |> String.replace("\\r", "\r")
    |> String.replace("\\t", "\t")
    |> String.replace("\\\"", "\"")
    |> String.replace("\\\\", "\\")
  end

  defp parse_value("'" <> rest) do
    strip_trailing_quote(rest, "'")
  end

  defp parse_value(value) do
    value
    |> strip_inline_comment()
    |> String.trim()
  end

  defp strip_trailing_quote(value, quote) do
    if String.ends_with?(value, quote) do
      String.slice(value, 0, byte_size(value) - byte_size(quote))
    else
      value
    end
  end

  defp strip_inline_comment(value) do
    case String.split(value, " #", parts: 2) do
      [head, _comment] -> head
      [head] -> head
    end
  end

  defp maybe_put_env(key, value) do
    if System.get_env(key) in [nil, ""] do
      System.put_env(key, value)
    end
  end

  defp valid_key?(key) do
    String.match?(key, ~r/^[A-Za-z_][A-Za-z0-9_]*$/)
  end
end
