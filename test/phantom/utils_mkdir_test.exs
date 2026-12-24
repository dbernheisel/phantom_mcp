defmodule Phantom.UtilsMkdirTest do
  # Changes PATH, which every test shares.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Phantom.Utils

  @moduletag :tmp_dir

  # What uutils' `mkdir`, the one in Ubuntu 26.04, does when something else
  # creates the folder between its check and its attempt.
  @lost_the_race """
  #!/bin/sh
  for folder; do :; done
  /bin/mkdir -m 755 -- "$folder"
  """

  setup %{tmp_dir: tmp_dir} do
    bin = Path.join(tmp_dir, "bin")
    File.mkdir!(bin)
    File.write!(Path.join(bin, "mkdir"), @lost_the_race)
    File.chmod!(Path.join(bin, "mkdir"), 0o755)

    path = System.fetch_env!("PATH")
    on_exit(fn -> System.put_env("PATH", path) end)
    System.put_env("PATH", "#{bin}:#{path}")
  end

  test "warns about a shared folder that mkdir says it created", %{tmp_dir: tmp_dir} do
    folder = Path.join(tmp_dir, "shared")
    path = Path.join(folder, "store.dets")

    log = capture_log(fn -> assert Utils.create_private_folder(path) == {:ok, path} end)

    assert Bitwise.band(File.stat!(folder).mode, 0o777) == 0o755
    assert log =~ "#{folder} is open to other users (mode 755)"
  end
end
