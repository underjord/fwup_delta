defmodule Mix.Tasks.Fwup.Delta do
  @shortdoc "Generate fwup delta between two firmware versions."

  @moduledoc """
  Generate fwup delta between two firmware versions.

  Usage:
    mix fwup.delta <old_fw> <new_fw>

  Example:
    mix fwup.delta my_old.fw my_new.fw
  """

  use Mix.Task

  @impl Mix.Task
  def run(argv) do
    case argv do
      [source, target] ->
        case FwupDelta.generate({:local, source}, {:local, target}) do
          {:ok, %{filepath: filepath}} ->
            Mix.shell().info("Delta file generated at #{filepath}")

          {:error, reason} ->
            Mix.shell().error("No delta file generated: #{inspect(reason)}")
            exit({:shutdown, 1})
        end

      _ ->
        Mix.shell().error("""
        Invalid arguments, needs source and target firmware file paths.
        """)

        exit({:shutdown, 1})
    end
  end
end
