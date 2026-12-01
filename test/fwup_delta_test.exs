defmodule FwupDeltaTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  @raw File.read!("test/fixtures/raw.conf")
  @raw_add_file File.read!("test/fixtures/raw-add-file.conf")
  @raw_two_files File.read!("test/fixtures/raw-two-files.conf")
  @fat File.read!("test/fixtures/fat.conf")
  @raw_encrypted File.read!("test/fixtures/raw-encrypted.conf")
  @mixed File.read!("test/fixtures/mixed.conf")
  @mixed_no_deltas File.read!("test/fixtures/mixed-no-deltas.conf")
  @pi_style File.read!("test/fixtures/pi-style.conf")
  @pi_style_delta File.read!("test/fixtures/pi-style-delta.conf")

  setup_all do
    with path_1 when is_binary(path_1) <- System.find_executable("mdir"),
         path_2 when is_binary(path_2) <- System.find_executable("mcopy") do
      :ok
    else
      _ ->
        flunk("Please install mtools to run these tests.")
    end
  end

  describe "firmware archive and delta updates" do
    defp offsets(start, parts_with_sizes) do
      {offsets, _} =
        parts_with_sizes
        |> Enum.reduce({[], start}, fn {field, size}, {fields, offset} ->
          fields = [{field, {offset, size}} | fields]
          {fields, offset + size}
        end)

      Enum.reverse(offsets)
    end

    defp build_fw!(path, fwup_path, data_path) do
      case System.cmd("fwup", ["-c", "-f", fwup_path, "-o", path],
             stderr_to_stdout: true,
             env: [
               {"TEST_1", data_path}
             ]
           ) do
        {_, 0} ->
          path

        {output, status} ->
          flunk("Error in fwup with status #{status}:\n#{output}")
      end
    end

    defp build_fw!(path, fwup_path, data_path_1, data_path_2) do
      case System.cmd("fwup", ["-c", "-f", fwup_path, "-o", path],
             stderr_to_stdout: true,
             env: [
               {"TEST_1", data_path_1},
               {"TEST_2", data_path_2}
             ]
           ) do
        {_, 0} ->
          path

        {output, status} ->
          flunk("Error in fwup with status #{status}:\n#{output}")
      end
    end

    defp complete!(fw_path, image_path) do
      case System.cmd("fwup", ["-a", "-d", image_path, "-i", fw_path, "-t", "complete"],
             stderr_to_stdout: true,
             env: []
           ) do
        {_, 0} ->
          image_path

        {output, status} ->
          flunk("Error in fwup with status #{status}:\n#{output}")
      end
    end

    defp upgrade!(fw_path, image_path) do
      case System.cmd("fwup", ["-a", "-d", image_path, "-i", fw_path, "-t", "upgrade"],
             stderr_to_stdout: true,
             env: []
           ) do
        {_, 0} ->
          image_path

        {output, status} ->
          flunk("Error in fwup with status #{status}:\n#{output}")
      end
    end

    defp sha256sum(path) do
      data = File.read!(path)
      :sha256 |> :crypto.hash(data) |> Base.encode64()
    end

    defp mcopy(img_path, offset, files, to_dir) do
      File.mkdir_p(to_dir)

      file_args =
        files
        |> Enum.map(fn file ->
          "::#{file}"
        end)

      args = ["-i", "#{img_path}@@#{offset * 512}"] ++ file_args ++ [to_dir]
      {_output, 0} = System.cmd("mdir", ["-i", "#{img_path}@@#{offset * 512}"], env: [])

      {_, 0} =
        System.cmd("mcopy", args, env: [])
    end

    defp same_fat_files?(base_dir, {img_a, offset_a}, {img_b, offset_b}, files) do
      path_a = Path.join(base_dir, "fat_a")
      path_b = Path.join(base_dir, "fat_b")
      mcopy(img_a, offset_a, files, path_a)
      mcopy(img_b, offset_b, files, path_b)

      for file <- files do
        a = File.read!(Path.join(path_a, file))
        b = File.read!(Path.join(path_b, file))
        assert a == b
      end
    end

    defp compare_images?({img_a, offset_a, size_a}, {img_b, offset_b, size_b}) do
      # fwup uses 512 byte blocks
      offset_a = offset_a * 512
      size_a = size_a * 512
      offset_b = offset_b * 512
      size_b = size_b * 512
      data_a = File.read!(img_a)
      data_b = File.read!(img_b)
      <<_::binary-size(offset_a), d1::binary-size(size_a), _::binary>> = data_a
      <<_::binary-size(offset_b), d2::binary-size(size_b), _::binary>> = data_b
      compare_data?(d1, d2, 0, true)
    end

    defp compare_data?(
           <<chunk_1::binary-size(512), d1::binary>>,
           <<chunk_2::binary-size(512), d2::binary>>,
           offset,
           valid?
         ) do
      valid? =
        if chunk_1 != chunk_2 do
          IO.puts("Difference at offset: #{offset} (#{trunc(offset / 512)})")
          find_diff(chunk_1, chunk_2)
          false
        else
          valid?
        end

      compare_data?(d1, d2, offset + 512, valid?)
    end

    defp compare_data?(<<chunk_1::binary>>, <<chunk_2::binary>>, offset, valid?) do
      if chunk_1 != chunk_2 do
        IO.puts("Difference at final offset: #{offset} (#{trunc(offset / 512)})")
        find_diff(chunk_1, chunk_2)
        false
      else
        valid?
      end
    end

    defp find_diff(chunk_1, chunk_2, byte \\ 0) do
      case {chunk_1, chunk_2} do
        {<<b1::8, r1::binary>>, <<b2::8, r2::binary>>} when b1 == b2 ->
          find_diff(r1, r2, byte + 1)

        {<<b1::8, r1::binary>>, <<b2::8, r2::binary>>} when b1 != b2 ->
          IO.puts("#{byte} @\t\t#{h(b1)}  #{h(b2)}")
          find_diff(r1, r2, byte + 1)

        {<<>>, <<>>} ->
          :ok
      end
    end

    defp h(b), do: inspect(b, as: :binary, base: :hex)

    @tag :tmp_dir
    test "generate valid delta for fat", %{tmp_dir: dir} do
      fwup_conf_path = Path.join(dir, "fwup.conf")
      File.write!(fwup_conf_path, @fat)

      data_path_1 = Path.join(dir, "data-1")
      data_1 = for _ <- 1..100, into: <<>>, do: random_bytes(36)
      File.write!(data_path_1, data_1)

      data_path_2 = Path.join(dir, "data-2")
      data_2 = for _ <- 1..100, into: data_1, do: random_bytes(36)
      File.write!(data_path_2, data_2)

      fw_a = build_fw!(Path.join(dir, "a.fw"), fwup_conf_path, data_path_1)
      fw_b = build_fw!(Path.join(dir, "b.fw"), fwup_conf_path, data_path_2)
      %{size: source_size} = File.stat!(fw_a)
      %{size: target_size} = File.stat!(fw_b)

      {:ok,
       %{
         filepath: delta_path,
         fwup_metadata: %{},
         size: delta_size,
         source_size: ^source_size,
         target_size: ^target_size
       }} =
        FwupDelta.do_generate(fw_a, fw_b, Path.join(dir, "delta.fw"), Path.join(dir, "work"))

      assert %{size: ^delta_size} = File.stat!(delta_path)

      img_a = complete!(fw_a, Path.join(dir, "a.img"))
      hash_a = sha256sum(img_a)
      img_b = complete!(fw_b, Path.join(dir, "b.img"))
      hash_b = sha256sum(img_b)

      # fs images are different
      assert hash_a != hash_b

      upgrade!(delta_path, img_a)

      offset_a = 4096
      size_a = 154_476
      assert compare_images?({img_b, offset_a, size_a}, {img_a, offset_a + size_a, size_a})
    end

    @tag :tmp_dir
    test "generate valid delta for raw fwup config", %{tmp_dir: dir} do
      fwup_conf_path = Path.join(dir, "fwup.conf")
      File.write!(fwup_conf_path, @raw)

      data_path_1 = Path.join(dir, "data-1")
      data_1 = for _ <- 1..100, into: <<>>, do: random_bytes(36)
      File.write!(data_path_1, data_1)

      data_path_2 = Path.join(dir, "data-2")
      data_2 = for _ <- 1..100, into: data_1, do: random_bytes(36)
      File.write!(data_path_2, data_2)

      fw_a = build_fw!(Path.join(dir, "a.fw"), fwup_conf_path, data_path_1)
      fw_b = build_fw!(Path.join(dir, "b.fw"), fwup_conf_path, data_path_2)
      %{size: source_size} = File.stat!(fw_a)
      %{size: target_size} = File.stat!(fw_b)

      {:ok,
       %{
         filepath: delta_path,
         fwup_metadata: %{},
         size: delta_size,
         source_size: ^source_size,
         target_size: ^target_size
       }} =
        FwupDelta.do_generate(fw_a, fw_b, Path.join(dir, "delta.fw"), Path.join(dir, "work"))

      assert %{size: ^delta_size} = File.stat!(delta_path)

      img_a = complete!(fw_a, Path.join(dir, "a.img"))
      hash_a = sha256sum(img_a)
      img_b = complete!(fw_b, Path.join(dir, "b.img"))
      hash_b = sha256sum(img_b)

      # fs images are different
      assert hash_a != hash_b

      upgrade!(delta_path, img_a)

      assert compare_images?({img_b, 1024, 1024}, {img_a, 2048, 1024})
    end

    @tag :tmp_dir
    test "generate valid delta for raw with non-existant new file fwup config", %{tmp_dir: dir} do
      source_conf_path = Path.join(dir, "fwup.conf")
      File.write!(source_conf_path, @raw)
      target_conf_path = Path.join(dir, "fwup.conf")
      File.write!(target_conf_path, @raw_add_file)

      data_path_1 = Path.join(dir, "data-1")
      data_1 = for _ <- 1..100, into: <<>>, do: random_bytes(36)
      File.write!(data_path_1, data_1)

      data_path_2 = Path.join(dir, "data-2")
      data_2 = for _ <- 1..100, into: data_1, do: random_bytes(36)
      File.write!(data_path_2, data_2)

      fw_a = build_fw!(Path.join(dir, "a.fw"), source_conf_path, data_path_1)
      fw_b = build_fw!(Path.join(dir, "b.fw"), target_conf_path, data_path_2)
      %{size: source_size} = File.stat!(fw_a)
      %{size: target_size} = File.stat!(fw_b)

      {:ok,
       %{
         filepath: delta_path,
         fwup_metadata: %{},
         size: delta_size,
         source_size: ^source_size,
         target_size: ^target_size
       }} =
        FwupDelta.do_generate(fw_a, fw_b, Path.join(dir, "delta.fw"), Path.join(dir, "work"))

      assert %{size: ^delta_size} = File.stat!(delta_path)

      img_a = complete!(fw_a, Path.join(dir, "a.img"))
      hash_a = sha256sum(img_a)
      img_b = complete!(fw_b, Path.join(dir, "b.img"))
      hash_b = sha256sum(img_b)

      # fs images are different
      assert hash_a != hash_b

      upgrade!(delta_path, img_a)

      assert compare_images?({img_b, 1024, 1024}, {img_a, 2048, 1024})
    end

    @tag :tmp_dir
    @tag :mtools
    test "generate valid delta for mixed fwup config", %{tmp_dir: dir} do
      fwup_conf_path = Path.join(dir, "fwup.conf")
      File.write!(fwup_conf_path, @mixed)

      data_path_1 = Path.join(dir, "data-1")
      data_1 = for _ <- 1..50_000, into: <<>>, do: random_bytes(36)
      File.write!(data_path_1, data_1)

      data_path_2 = Path.join(dir, "data-2")
      new_data_2 = for _ <- 1..50_000, into: <<>>, do: random_bytes(36)
      data_2 = data_1 <> new_data_2
      File.write!(data_path_2, data_2)

      fw_a = build_fw!(Path.join(dir, "a.fw"), fwup_conf_path, data_path_1)
      fw_b = build_fw!(Path.join(dir, "b.fw"), fwup_conf_path, data_path_2)
      %{size: source_size} = File.stat!(fw_a)
      %{size: target_size} = File.stat!(fw_b)

      {:ok,
       %{
         filepath: delta_path,
         fwup_metadata: %{},
         size: delta_size,
         source_size: ^source_size,
         target_size: ^target_size
       }} =
        FwupDelta.do_generate(fw_a, fw_b, Path.join(dir, "delta.fw"), Path.join(dir, "work"))

      assert %{size: ^delta_size} = File.stat!(delta_path)

      img_a = complete!(fw_a, Path.join(dir, "a.img"))
      hash_a = sha256sum(img_a)
      img_b = complete!(fw_b, Path.join(dir, "b.img"))
      hash_b = sha256sum(img_b)

      # fs images are different
      assert hash_a != hash_b

      upgrade!(delta_path, img_a)

      boot_size = 154_476
      root_size = 20_480

      [
        boot_a: {boot_a_offset, _boot_a_size},
        boot_b: {boot_b_offset, _boot_b_size},
        root_a: {root_a_offset, root_a_size},
        root_b: {root_b_offset, root_b_size}
      ] =
        offsets(4096,
          boot_a: boot_size,
          boot_b: boot_size,
          root_a: root_size,
          root_b: root_size
        )

      # Validate Boot A having been patched to match Boot B
      assert same_fat_files?(dir, {img_a, boot_b_offset}, {img_b, boot_a_offset}, ["second"])

      # Validate Root A having been patched to match Root B
      assert compare_images?(
               {img_b, root_a_offset, root_a_size},
               {img_a, root_b_offset, root_b_size}
             )
    end

    @tag :tmp_dir
    @tag :mtools
    test "generate valid delta for encrypted raw fwup config", %{tmp_dir: dir} do
      fwup_conf_path = Path.join(dir, "fwup.conf")
      File.write!(fwup_conf_path, @raw_encrypted)

      data_path_1 = Path.join(dir, "data-1")
      data_1 = for _ <- 1..100, into: <<>>, do: random_bytes(36)
      File.write!(data_path_1, data_1)

      data_path_2 = Path.join(dir, "data-2")
      data_2 = for _ <- 1..100, into: data_1, do: random_bytes(36)
      File.write!(data_path_2, data_2)

      fw_a = build_fw!(Path.join(dir, "a.fw"), fwup_conf_path, data_path_1)
      fw_b = build_fw!(Path.join(dir, "b.fw"), fwup_conf_path, data_path_2)
      %{size: source_size} = File.stat!(fw_a)
      %{size: target_size} = File.stat!(fw_b)

      {:ok,
       %{
         filepath: delta_path,
         fwup_metadata: %{},
         size: delta_size,
         source_size: ^source_size,
         target_size: ^target_size
       }} =
        FwupDelta.do_generate(fw_a, fw_b, Path.join(dir, "delta.fw"), Path.join(dir, "work"))

      assert %{size: ^delta_size} = File.stat!(delta_path)

      img_a = complete!(fw_a, Path.join(dir, "a.img"))
      hash_a = sha256sum(img_a)
      img_b = complete!(fw_b, Path.join(dir, "b.img"))
      hash_b = sha256sum(img_b)

      # fs images are different
      assert hash_a != hash_b

      upgrade!(delta_path, img_a)

      assert compare_images?({img_b, 1024, 1024}, {img_a, 2048, 1024})
    end

    @tag :tmp_dir
    @tag :mtools
    test "do not generate delta for encrypted delta for incompatible config, missing encryption options",
         %{
           tmp_dir: dir
         } do
      enc_conf_path = Path.join(dir, "a.conf")
      File.write!(enc_conf_path, @raw_encrypted)
      raw_conf_path = Path.join(dir, "b.conf")
      File.write!(raw_conf_path, @raw)

      data_path_1 = Path.join(dir, "data-1")
      data_1 = for _ <- 1..100, into: <<>>, do: random_bytes(36)
      File.write!(data_path_1, data_1)

      data_path_2 = Path.join(dir, "data-2")
      data_2 = for _ <- 1..100, into: data_1, do: random_bytes(36)
      File.write!(data_path_2, data_2)

      fw_a = build_fw!(Path.join(dir, "a.fw"), enc_conf_path, data_path_1)
      fw_b = build_fw!(Path.join(dir, "b.fw"), raw_conf_path, data_path_2)

      {:error, [err]} =
        FwupDelta.do_generate(fw_a, fw_b, Path.join(dir, "delta.fw"), Path.join(dir, "work"))

      assert err =~
               "Target uses raw deltas and source firmware uses encryption for the same resource but target firmware has no cipher or"
    end

    @tag :tmp_dir
    test "do not generate deltas if not enabled", %{tmp_dir: dir} do
      fwup_conf_path = Path.join(dir, "fwup.conf")
      File.write!(fwup_conf_path, @mixed_no_deltas)

      data_path_1 = Path.join(dir, "data-1")
      data_1 = for _ <- 1..50_000, into: <<>>, do: random_bytes(36)
      File.write!(data_path_1, data_1)

      data_path_2 = Path.join(dir, "data-2")
      new_data_2 = for _ <- 1..50_000, into: <<>>, do: random_bytes(36)
      data_2 = data_1 <> new_data_2
      File.write!(data_path_2, data_2)

      fw_a = build_fw!(Path.join(dir, "a.fw"), fwup_conf_path, data_path_1)
      fw_b = build_fw!(Path.join(dir, "b.fw"), fwup_conf_path, data_path_2)

      {:error, :no_delta_support_in_firmware} =
        FwupDelta.do_generate(fw_a, fw_b, Path.join(dir, "delta.fw"), Path.join(dir, "work"))
    end

    @tag :tmp_dir
    test "verify that a firmware is delta updatable", %{tmp_dir: dir} do
      fwup_conf_path = Path.join(dir, "fwup.conf")
      File.write!(fwup_conf_path, @pi_style_delta)

      data_path_1 = Path.join(dir, "data-1")
      data_1 = for _ <- 1..100, into: <<>>, do: random_bytes(36)
      File.write!(data_path_1, data_1)

      data_path_2 = Path.join(dir, "data-2")
      data_2 = for _ <- 1..100, into: data_1, do: random_bytes(36)
      File.write!(data_path_2, data_2)

      fw_a = build_fw!(Path.join(dir, "a.fw"), fwup_conf_path, data_path_1)
      fw_b = build_fw!(Path.join(dir, "b.fw"), fwup_conf_path, data_path_2)
      %{size: source_size} = File.stat!(fw_a)
      %{size: target_size} = File.stat!(fw_b)

      {:ok,
       %{
         filepath: delta_path,
         fwup_metadata: %{},
         size: delta_size,
         source_size: ^source_size,
         target_size: ^target_size
       }} =
        FwupDelta.do_generate(fw_a, fw_b, Path.join(dir, "delta.fw"), Path.join(dir, "work"))

      %{size: ^delta_size} = File.stat!(delta_path)

      img_a = complete!(fw_a, Path.join(dir, "a.img"))
      hash_a = sha256sum(img_a)
      img_b = complete!(fw_b, Path.join(dir, "b.img"))
      hash_b = sha256sum(img_b)

      # fs images are different
      assert hash_a != hash_b

      # Upgrade A to B
      upgrade!(delta_path, img_a)
      # Upgrading twice should make both slots identical
      upgrade!(delta_path, img_a)

      # Upgrade non-delta B to B, should make both slots identical
      upgrade!(fw_b, img_b)
      # Upgrade it again to match the slot situation/uboot-env
      upgrade!(fw_b, img_b)

      hash_a = sha256sum(img_a)
      hash_b = sha256sum(img_b)
      %{size: size_a} = File.stat!(img_a)
      # -32 to skip uboot
      fwup_size_a = trunc(size_a / 512) - 32
      %{size: size_b} = File.stat!(img_b)
      fwup_size_b = trunc(size_b / 512) - 32
      assert compare_images?({img_a, 32, fwup_size_a}, {img_b, 32, fwup_size_b})
      assert hash_a == hash_b
    end

    @tag :tmp_dir
    @tag :mtools
    test "verify that a firmware is not delta updatable but file generated is okay", %{
      tmp_dir: dir
    } do
      fwup_conf_path = Path.join(dir, "fwup.conf")
      File.write!(fwup_conf_path, @pi_style)

      data_path_1 = Path.join(dir, "data-1")
      data_1 = for _ <- 1..100, into: <<>>, do: random_bytes(36)
      File.write!(data_path_1, data_1)

      data_path_2 = Path.join(dir, "data-2")
      data_2 = for _ <- 1..100, into: data_1, do: random_bytes(36)
      File.write!(data_path_2, data_2)

      fw_a = build_fw!(Path.join(dir, "a.fw"), fwup_conf_path, data_path_1)
      fw_b = build_fw!(Path.join(dir, "b.fw"), fwup_conf_path, data_path_2)

      %{size: source_size} = File.stat!(fw_a)
      %{size: target_size} = File.stat!(fw_b)

      {:ok,
       %{
         filepath: delta_path,
         fwup_metadata: %{},
         size: delta_size,
         source_size: ^source_size,
         target_size: ^target_size
       }} =
        FwupDelta.do_generate(fw_a, fw_b, Path.join(dir, "delta.fw"), Path.join(dir, "work"))

      assert %{size: ^delta_size} = File.stat!(delta_path)

      img_a = complete!(fw_a, Path.join(dir, "a.img"))
      hash_a = sha256sum(img_a)
      img_b = complete!(fw_b, Path.join(dir, "b.img"))
      hash_b = sha256sum(img_b)

      # fs images are different
      assert hash_a != hash_b

      # Upgrade A to B
      upgrade!(delta_path, img_a)

      # Upgrading twice should make both slots identical
      upgrade!(delta_path, img_a)

      # Upgrade non-delta B to B, should make both slots identical
      upgrade!(fw_b, img_b)
      # Upgrade it again to match the slot situation/uboot-env
      upgrade!(fw_b, img_b)

      boot_size = 77_260
      root_size = 57_8088
      app_size = 1_048_576

      [
        boot_a: {boot_a_offset, _boot_a_size},
        boot_b: {boot_b_offset, _boot_b_size},
        root_a: {root_a_offset, _root_a_size},
        root_b: {root_b_offset, _root_b_size},
        app: {_, _}
      ] =
        offsets(63,
          boot_a: boot_size,
          boot_b: boot_size,
          root_a: root_size,
          root_b: root_size,
          app: app_size
        )

      # Validate Boot A having been patched to match Boot B
      assert same_fat_files?(dir, {img_a, boot_b_offset}, {img_b, boot_a_offset}, ["first"])
      assert compare_images?({img_a, root_b_offset, root_size}, {img_b, root_a_offset, root_size})
    end

    @tag :tmp_dir
    test "delta files are inserted in order", %{tmp_dir: dir} do
      fwup_conf_path = Path.join(dir, "fwup.conf")
      File.write!(fwup_conf_path, @mixed)

      data_path_1 = Path.join(dir, "data-1")
      data_1 = for _ <- 1..100, into: <<>>, do: random_bytes(36)
      File.write!(data_path_1, data_1)

      data_path_2 = Path.join(dir, "data-2")
      data_2 = for _ <- 1..100, into: data_1, do: random_bytes(36)
      File.write!(data_path_2, data_2)

      fw_a = build_fw!(Path.join(dir, "a.fw"), fwup_conf_path, data_path_1)
      fw_b = build_fw!(Path.join(dir, "b.fw"), fwup_conf_path, data_path_2)
      %{size: source_size} = File.stat!(fw_a)
      %{size: target_size} = File.stat!(fw_b)

      {:ok,
       %{
         filepath: delta_path,
         fwup_metadata: %{},
         source_size: ^source_size,
         target_size: ^target_size
       }} =
        FwupDelta.do_generate(fw_a, fw_b, Path.join(dir, "delta.fw"), Path.join(dir, "work"))

      # Target firmware order, without the file the upgrade task does not use
      assert {"""
              meta.conf
              data/first
              data/second
              data/third
              """, 0} = System.cmd("unzip", ["-Z1", fw_b])

      assert {"""
              meta.conf
              data/first
              data/second
              """, 0} = System.cmd("unzip", ["-Z1", delta_path])
    end

    @tag :tmp_dir
    test "use the target firmware's block cache size as the source window", %{tmp_dir: dir} do
      source_conf_path = Path.join(dir, "source.conf")
      File.write!(source_conf_path, @raw)
      target_conf_path = Path.join(dir, "target.conf")
      File.write!(target_conf_path, "block-cache-size-mb = 2\n" <> @raw)

      data_path_1 = Path.join(dir, "data-1")
      data_1 = for _ <- 1..100, into: <<>>, do: random_bytes(36)
      File.write!(data_path_1, data_1)

      data_path_2 = Path.join(dir, "data-2")
      data_2 = for _ <- 1..100, into: data_1, do: random_bytes(36)
      File.write!(data_path_2, data_2)

      fw_a = build_fw!(Path.join(dir, "a.fw"), source_conf_path, data_path_1)
      fw_b = build_fw!(Path.join(dir, "b.fw"), target_conf_path, data_path_2)

      {result, log} =
        with_log(fn ->
          FwupDelta.do_generate(fw_a, fw_b, Path.join(dir, "delta.fw"), Path.join(dir, "work"))
        end)

      assert {:ok, %{filepath: delta_path, fwup_metadata: %{block_cache_size_mb: 2}}} = result
      assert log =~ "Using a source window of 2 MB"

      img_a = complete!(fw_a, Path.join(dir, "a.img"))
      img_b = complete!(fw_b, Path.join(dir, "b.img"))

      upgrade!(delta_path, img_a)

      assert compare_images?({img_b, 1024, 1024}, {img_a, 2048, 1024})
    end

    @tag :tmp_dir
    test "do not generate individual delta patches that would be larger than the target", %{
      tmp_dir: dir
    } do
      fwup_conf_path = Path.join(dir, "fwup.conf")
      File.write!(fwup_conf_path, @raw_two_files)

      File.mkdir(Path.join(dir, "source"))

      data_path_source_1 = Path.join([dir, "source", "data-1"])
      data_source_1 = random_bytes(10)
      File.write!(data_path_source_1, data_source_1)

      data_path_source_2 = Path.join([dir, "source", "data-2"])
      data_source_2 = random_bytes(100)
      File.write!(data_path_source_2, data_source_2)

      File.mkdir(Path.join(dir, "target"))

      data_path_target_1 = Path.join([dir, "target", "data-1"])
      data_target_1 = data_source_1
      File.write!(data_path_target_1, data_target_1)

      data_path_target_2 = Path.join([dir, "target", "data-2"])
      data_target_2 = data_source_2 <> random_bytes(20)
      File.write!(data_path_target_2, data_target_2)

      fw_a =
        build_fw!(Path.join(dir, "a.fw"), fwup_conf_path, data_path_source_1, data_path_source_2)

      fw_b =
        build_fw!(Path.join(dir, "b.fw"), fwup_conf_path, data_path_target_1, data_path_target_2)

      %{size: source_size} = File.stat!(fw_a)
      %{size: target_size} = File.stat!(fw_b)

      {:ok,
       %{
         filepath: delta_path,
         fwup_metadata: %{},
         size: delta_size,
         source_size: ^source_size,
         target_size: ^target_size
       }} =
        FwupDelta.do_generate(fw_a, fw_b, Path.join(dir, "delta.fw"), Path.join(dir, "work"))

      assert %{size: ^delta_size} = File.stat!(delta_path)
      assert delta_size < target_size

      # The tiny file is shipped as it is, not as a patch
      assert {^data_target_1, 0} = System.cmd("unzip", ["-p", delta_path, "data/first"])
      refute match?({^data_target_2, 0}, System.cmd("unzip", ["-p", delta_path, "data/second"]))

      img_a = complete!(fw_a, Path.join(dir, "a.img"))
      img_b = complete!(fw_b, Path.join(dir, "b.img"))

      upgrade!(delta_path, img_a)

      assert compare_images?({img_b, 1024, 1024}, {img_a, 2048, 1024})
    end

    @tag :tmp_dir
    test "do not generate deltas if all generated files are larger than the target file", %{
      tmp_dir: dir
    } do
      fwup_conf_path = Path.join(dir, "fwup.conf")
      File.write!(fwup_conf_path, @raw)

      data_path_1 = Path.join(dir, "data-1")
      data_1 = random_bytes(10)
      File.write!(data_path_1, data_1)

      data_path_2 = Path.join(dir, "data-2")
      data_2 = data_1
      File.write!(data_path_2, data_2)

      fw_a = build_fw!(Path.join(dir, "a.fw"), fwup_conf_path, data_path_1)
      fw_b = build_fw!(Path.join(dir, "b.fw"), fwup_conf_path, data_path_2)
      %{size: source_size} = File.stat!(fw_a)
      %{size: target_size} = File.stat!(fw_b)

      assert source_size == target_size

      delta_path = Path.join(dir, "delta.fw")

      assert {:error, :no_changes_in_delta} =
               FwupDelta.do_generate(fw_a, fw_b, delta_path, Path.join(dir, "work"))

      refute File.exists?(delta_path)
    end

    @tag :tmp_dir
    test "fail to generate delta that is larger than the target", %{tmp_dir: dir} do
      fwup_conf_path = Path.join(dir, "fwup.conf")
      File.write!(fwup_conf_path, @raw)

      data_path_1 = Path.join(dir, "data-1")
      data_1 = <<0::size(32 * 8)>>
      File.write!(data_path_1, data_1)

      data_path_2 = Path.join(dir, "data-2")
      data_2 = data_1
      File.write!(data_path_2, data_2)

      fw_a = build_fw!(Path.join(dir, "a.fw"), fwup_conf_path, data_path_1)
      fw_b = build_fw!(Path.join(dir, "b.fw"), fwup_conf_path, data_path_2)

      delta_path = Path.join(dir, "delta.fw")

      assert {:error, :delta_larger_than_target} =
               FwupDelta.do_generate(fw_a, fw_b, delta_path, Path.join(dir, "work"))

      refute File.exists?(delta_path)
    end
  end

  defp random_bytes(size) do
    :rand.bytes(size)
  end
end
