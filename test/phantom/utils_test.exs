defmodule Phantom.UtilsTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Phantom.Utils

  @moduletag :tmp_dir

  defp mode(path), do: Bitwise.band(File.stat!(path).mode, 0o777)

  test "a new folder is private from the moment others can see it", %{tmp_dir: tmp_dir} do
    for round <- 1..100 do
      folder = Path.join([tmp_dir, "parent", "#{round}"])
      watchers = for _ <- 1..2, do: Task.async(fn -> first_mode(folder) end)

      assert {:ok, _path} = Utils.create_private_folder(Path.join(folder, "store.dets"))
      assert [mode(folder) | Task.await_many(watchers)] |> Enum.uniq() == [0o700]
    end

    assert length(File.ls!(Path.join(tmp_dir, "parent"))) == 100
  end

  test "callers that start together share a private folder", %{tmp_dir: tmp_dir} do
    log =
      capture_log(fn ->
        for round <- 1..5 do
          folder = Path.join([tmp_dir, "parent", "#{round}"])

          callers =
            for n <- 1..4 do
              Task.async(fn ->
                path = Path.join(folder, "#{n}.dets")
                {:ok, ^path} = Utils.create_private_folder(path)
                File.write!(path, "")
                mode(folder)
              end)
            end

          assert callers |> Task.await_many() |> Enum.uniq() == [0o700]
          assert length(File.ls!(folder)) == 4
        end
      end)

    refute log =~ "#{tmp_dir}/parent"
  end

  test "keeps a folder that something else creates at the same moment", %{tmp_dir: tmp_dir} do
    log =
      capture_log(fn ->
        kept =
          for round <- 1..200, reduce: [] do
            kept ->
              folder = Path.join(tmp_dir, "#{round}")
              other = Task.async(fn -> create_folder(folder) end)
              {:ok, _path} = Utils.create_private_folder(Path.join(folder, "store.dets"))

              case Task.await(other) do
                {:ok, created} ->
                  assert Map.take(File.stat!(folder), [:inode, :mode]) == created
                  [created.mode | kept]

                {:error, :eexist} ->
                  assert mode(folder) == 0o700
                  kept
              end
          end

        send(self(), {:kept, kept})
      end)

    assert_received {:kept, [_ | _] = kept}
    shared = Enum.count(kept, &(Bitwise.band(&1, 0o077) != 0))
    assert length(String.split(log, "is open to other users")) == shared + 1
  end

  # Not through a shell, so it's the quicker of the two about as often as not.
  defp create_folder(folder) do
    Process.sleep(Enum.random(0..4))

    with :ok <- File.mkdir(folder),
         do: {:ok, Map.take(File.stat!(folder), [:inode, :mode])}
  end

  test "creates a private folder for a path with dots in it", %{tmp_dir: tmp_dir} do
    for {dots, folder} <- [{"a/.", "a"}, {"b/missing/..", "b"}, {"c/./d/../e", "c/e"}] do
      path = Path.join([tmp_dir, dots, "store.dets"])
      folder = Path.join(tmp_dir, folder)

      assert {:ok, opened} = Utils.create_private_folder(path)
      assert opened == Path.join(folder, "store.dets")
      assert mode(folder) == 0o700
      assert Utils.create_private_folder(path) |> elem(1) |> File.write("") == :ok
      assert File.exists?(opened)
    end
  end

  test "keeps a path that works, whatever its dots and links lead to", %{tmp_dir: tmp_dir} do
    File.mkdir_p!(Path.join(tmp_dir, "elsewhere/sub"))
    File.chmod!(Path.join(tmp_dir, "elsewhere"), 0o700)
    File.ln_s!(Path.join(tmp_dir, "elsewhere/sub"), Path.join(tmp_dir, "link"))
    path = Path.join(tmp_dir, "link/../store.dets")

    assert Utils.create_private_folder(path) == {:ok, path}
    File.write!(path, "")
    assert File.exists?(Path.join(tmp_dir, "elsewhere/store.dets"))
  end

  test "creates a folder with as long a name as a folder can have", %{tmp_dir: tmp_dir} do
    folder = Path.join(tmp_dir, String.duplicate("a", 255))

    assert {:ok, _path} = Utils.create_private_folder(Path.join(folder, "store.dets"))
    assert mode(folder) == 0o700
  end

  if :os.type() == {:unix, :darwin} do
    test "a new folder doesn't inherit who else may enter it", %{tmp_dir: tmp_dir} do
      rule = "everyone allow list,search,readattr,file_inherit,directory_inherit"
      {_, 0} = System.cmd("/bin/chmod", ["+a", rule, tmp_dir])
      folder = Path.join(tmp_dir, "new")

      assert {:ok, _path} = Utils.create_private_folder(Path.join(folder, "store.dets"))
      assert {rules, 0} = System.cmd("/bin/ls", ["-lde", folder])
      refute rules =~ "allow"
    end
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
