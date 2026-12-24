defmodule Phantom.UtilsTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Phantom.Utils

  @moduletag :tmp_dir

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  test "a new folder is private from the moment others can see it", %{tmp_dir: tmp_dir} do
    log =
      capture_log(fn ->
        for round <- 1..200 do
          folder = Path.join([tmp_dir, "parent", "#{round}"])
          watchers = for _ <- 1..2, do: Task.async(fn -> first_mode(folder) end)

          # Stores that start together.
          callers =
            for n <- 1..4 do
              Task.async(fn ->
                path = Path.join(folder, "#{n}.dets")
                :ok = Utils.create_private_folder(path)
                File.write!(path, "")
                mode(folder)
              end)
            end

          assert (watchers ++ callers) |> Task.await_many() |> Enum.uniq() == [0o700]
          assert length(File.ls!(folder)) == 4
        end
      end)

    refute log =~ "#{tmp_dir}/parent"
    assert length(File.ls!(Path.join(tmp_dir, "parent"))) == 200
  end

  defp first_mode(path) do
    case File.stat(path) do
      {:ok, %{mode: mode}} -> Bitwise.band(mode, 0o777)
      {:error, :enoent} -> first_mode(path)
    end
  end

  test "gives up on a parent that is a broken link", %{tmp_dir: tmp_dir} do
    link = Path.join(tmp_dir, "link")
    File.ln_s!(Path.join(tmp_dir, "missing"), link)

    assert {:error, _reason} = Utils.create_private_folder(Path.join([link, "new", "store.dets"]))
  end

  test "refuses a file in the folder's place", %{tmp_dir: tmp_dir} do
    folder = Path.join(tmp_dir, "file")
    File.write!(folder, "")

    assert Utils.create_private_folder(Path.join(folder, "store.dets")) == {:error, :enotdir}
  end
end
