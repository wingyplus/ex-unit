defmodule Sample do
  require Logger

  def encode(term) do
    Logger.info("encoding #{inspect(term)}")
    Jason.encode!(term)
  end
end
