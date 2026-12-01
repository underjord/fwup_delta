defmodule FwupDelta do
  @moduledoc """
  Generate delta firmware files based on input source and target firmwares.
  """

  require Logger

  # Below this size a patch cannot be smaller than the file it replaces: the
  # xdelta3 overhead alone takes more room in the best case.
  @delta_overhead_limit 22

  @type firmware() :: {:url, String.t()} | {:local, String.t()}
  @type confirmed_path() :: String.t()

  @typedoc """
  On delta creation we get a file, we get some size information and we get any
  tool metadata that we should store about the delta archive. Maybe minimum
  required tool version for example.
  """
  @type delta_created() :: %{
          filepath: String.t(),
          size: non_neg_integer(),
          source_size: non_neg_integer(),
          target_size: non_neg_integer(),
          fwup_metadata: map()
        }

  @spec generate(firmware(), firmware()) :: {:ok, delta_created()} | {:error, term()}
  def generate(source, target) do
    dir =
      Path.join([
        System.tmp_dir!(),
        DateTime.to_iso8601(DateTime.utc_now()),
        to_string(System.unique_integer([:positive]))
      ])

    :ok = File.mkdir_p(dir)
    output_path = Path.join(dir, "delta.fw")

    with {:ok, source_path} <- fetch(source),
         {:ok, target_path} <- fetch(target) do
      do_generate(source_path, target_path, output_path, dir)
    end
  end

  @doc """
  Generate a delta from the firmware at `source_path` to the firmware at
  `target_path`, writing it to `output_path`.

  The delta starts as a copy of the target firmware. Each file the upgrade
  tasks can apply as a delta is replaced by an xdelta3 patch, but only when the
  patch is smaller than the file it replaces. Files the upgrade tasks do not use
  are removed.

  Besides errors from reading, extracting or validating the firmware, this
  returns:

    * `{:error, :no_delta_support_in_firmware}` when the target firmware has no
      delta-enabled resources.
    * `{:error, :no_changes_in_delta}` when no file got a patch smaller than
      itself, so the delta would only be the target firmware again.
    * `{:error, :delta_larger_than_target}` when the finished delta is not
      smaller than the target firmware.

  On these errors nothing is left at `output_path`.
  """
  @spec do_generate(
          source_path :: String.t(),
          target_path :: String.t(),
          output_path :: String.t(),
          work_dir :: String.t()
        ) :: {:ok, delta_created()} | {:error, term()}
  def do_generate(source_path, target_path, output_path, work_dir) do
    source_work_dir = Path.join(work_dir, "source")
    target_work_dir = Path.join(work_dir, "target")
    output_work_dir = Path.join(work_dir, "output")
    output_path = Path.expand(output_path)

    with :ok <- File.mkdir_p(work_dir),
         :ok <- File.mkdir_p(source_work_dir),
         :ok <- File.mkdir_p(target_work_dir),
         :ok <- File.mkdir_p(output_work_dir),
         {:ok, %{size: source_size}} <- File.stat(source_path),
         {:ok, %{size: target_size}} <- File.stat(target_path),
         {_, 0} <- System.cmd("unzip", ["-qq", source_path, "-d", source_work_dir], env: []),
         {_, 0} <- System.cmd("unzip", ["-qq", target_path, "-d", target_work_dir], env: []),
         {:ok, source_meta_conf} <- File.read(Path.join(source_work_dir, "meta.conf")),
         {:ok, target_meta_conf} <- File.read(Path.join(target_work_dir, "meta.conf")),
         {:ok, tool_metadata} <- get_tool_metadata(Path.join(target_work_dir, "meta.conf")),
         :ok <- Confuse.Fwup.validate_delta(source_meta_conf, target_meta_conf),
         {:ok, deltas} <- Confuse.Fwup.get_delta_files(Path.join(target_work_dir, "meta.conf")),
         {:ok, task_files} <-
           Confuse.Fwup.get_upgrade_tasks_files_from_config(target_meta_conf),
         {:ok, all_delta_files} <- delta_files(deltas) do
      Logger.info("Generating delta for files: #{Enum.join(all_delta_files, ", ")}")

      source_window = source_window_args(tool_metadata)
      target_data_dir = Path.join(target_work_dir, "data")

      data_files =
        for absolute <- Path.wildcard(Path.join(target_data_dir, "**")),
            not File.dir?(absolute) do
          Path.relative_to(absolute, target_data_dir)
        end

      patched =
        data_files
        |> Enum.filter(&(&1 in all_delta_files))
        |> Enum.map(
          &maybe_generate_delta(
            &1,
            source_work_dir,
            target_work_dir,
            output_work_dir,
            source_window
          )
        )
        |> Enum.reject(&is_nil/1)

      unused = for file <- data_files, file not in task_files, do: Path.join("data", file)

      # Start from a copy of the target firmware and swap in only the patches
      # that pay off. Everything else, including the entry order fwup needs
      # (meta.conf.* and meta.conf first), stays as the target was built.
      with {:patched, [_ | _]} <- {:patched, patched},
           :ok <- File.cp(target_path, output_path),
           :ok <- zip(["-9", output_path | patched], output_work_dir),
           :ok <- if(unused == [], do: :ok, else: zip(["-d", output_path | unused], work_dir)),
           {:ok, %{size: size}} <- File.stat(output_path),
           {:smaller, true} <- {:smaller, size < target_size} do
        {:ok,
         %{
           filepath: output_path,
           size: size,
           source_size: source_size,
           target_size: target_size,
           fwup_metadata: tool_metadata
         }}
      else
        {:patched, []} ->
          {:error, :no_changes_in_delta}

        {:smaller, false} ->
          _ = File.rm(output_path)
          {:error, :delta_larger_than_target}

        {:error, _} = error ->
          _ = File.rm(output_path)
          error
      end
    end
  end

  # Returns the archive path of the patch for `file` (relative to the output
  # work dir), or nil when the target file should be shipped as it is.
  defp maybe_generate_delta(
         file,
         source_work_dir,
         target_work_dir,
         output_work_dir,
         source_window
       ) do
    path = Path.join("data", file)
    source_filepath = Path.join(source_work_dir, path)
    target_filepath = Path.join(target_work_dir, path)
    output_filepath = Path.join(output_work_dir, path)

    with {:ok, %{size: source_size}} <- File.stat(source_filepath),
         %{size: target_size} = File.stat!(target_filepath),
         :ok <- check_target_size(path, target_size) do
      :ok = File.mkdir_p(Path.dirname(output_filepath))

      args =
        source_window ++
          ["-A", "-S", "-f", "-s", source_filepath, target_filepath, output_filepath]

      {_, 0} = System.cmd("xdelta3", args, stderr_to_stdout: true, env: [])
      %{size: delta_size} = File.stat!(output_filepath)

      sizes = "#{mb(source_size)} MB to #{mb(target_size)} MB via delta of #{mb(delta_size)} MB"

      if delta_size < target_size do
        Logger.info("Generated delta for #{path}, from #{sizes}")
        path
      else
        Logger.info("Skipping delta for #{path}, it is not smaller than the file: #{sizes}")
        nil
      end
    else
      # Not in the source firmware: a new file, shipped whole.
      {:error, :enoent} -> nil
      :skip -> nil
    end
  end

  # The xdelta3 source window decides how large a patch can get and how much
  # memory applying it takes: a larger window gives a smaller patch but needs
  # more RAM on the device. When the firmware sets block-cache-size-mb, use that
  # as the window. This is the target firmware's value on purpose, so that if
  # devices run out of memory applying deltas, rebuilding the target with a
  # smaller block cache fixes it. Without the setting, xdelta3 uses its default.
  defp source_window_args(%{block_cache_size_mb: mb}) when is_integer(mb) and mb > 0 do
    Logger.info("Using a source window of #{mb} MB to match block-cache-size-mb")
    ["-B", Integer.to_string(mb * 1024 * 1024)]
  end

  defp source_window_args(_tool_metadata), do: []

  defp check_target_size(path, size) when size < @delta_overhead_limit do
    Logger.info("Skipping delta for #{path}, it is under #{@delta_overhead_limit} bytes.")
    :skip
  end

  defp check_target_size(_path, _size), do: :ok

  defp mb(bytes), do: Float.round(bytes / 1024 / 1024, 1)

  defp zip(args, cd) do
    case System.cmd("zip", ["-q" | args], cd: cd, stderr_to_stdout: true, env: []) do
      {_, 0} -> :ok
      {output, status} -> {:error, {:zip_failed, status, output}}
    end
  end

  defp fetch({:url, url}) do
    download(url)
  end

  defp fetch({:local, local_path}) do
    case File.stat(local_path) do
      {:ok, _} ->
        {:ok, local_path}

      {:error, reason} ->
        {:error, {:local, reason}}
    end
  end

  defp download(url) do
    dir = System.tmp_dir!()
    filename = "#{System.unique_integer([:positive])}.fw"
    filepath = Path.join(dir, filename)

    case :httpc.request(
           :get,
           {url |> to_charlist, []},
           [],
           stream: filepath |> to_charlist
         ) do
      {:ok, :saved_to_file} ->
        {:ok, filepath}

      reason ->
        {:error, {:download_failed, reason}}
    end
  end

  defp get_tool_metadata(meta_conf_path) do
    with {:ok, feature_usage} <- Confuse.Fwup.get_feature_usage(meta_conf_path) do
      tool_metadata =
        for {key, value} <- Map.from_struct(feature_usage), into: %{} do
          case value do
            %Version{} ->
              {key, Version.to_string(value)}

            _ ->
              {key, value}
          end
        end

      {:ok, tool_metadata}
    end
  end

  defp delta_files(deltas) do
    deltas
    |> Enum.flat_map(fn {_k, files} ->
      files
    end)
    |> Enum.uniq()
    |> case do
      [] -> {:error, :no_delta_support_in_firmware}
      delta_files -> {:ok, delta_files}
    end
  end
end
