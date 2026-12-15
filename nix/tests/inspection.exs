# Trusted test-VM startup policy. The systemd service exposes one read-only
# inspection to the owner through its normal signed execution endpoint.
Application.put_env(:exos, ExOS.Dispatcher, %{
  {"macus", "owner", "exos-test", "system.sample", "2"} => ["host.inspect"]
})

Application.put_env(:exos, ExOS.Executions, %{
  {"macus", "owner", "exos-test"} => %{read_own: true, submit: [{"system.sample", "2", %{}}]}
})

:ok = ExOS.Capability.Registry.register(ExOS.Inspection.Host)
IO.puts("ExOS test inspection ready")
