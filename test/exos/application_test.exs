defmodule ExOS.ApplicationTest do
  use ExUnit.Case, async: true

  test "the OTP application starts its named supervisor" do
    assert is_pid(Process.whereis(ExOS.Supervisor))
    assert is_list(Supervisor.which_children(ExOS.Supervisor))
  end
end
