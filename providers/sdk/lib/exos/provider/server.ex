defmodule ExOS.Provider.Server do
  @moduledoc """
  Everything a provider runs, as one supervisor for the provider's own tree.

  Options:

    * `:bundle` (required) - from `ExOS.Provider.Bundle.load!/3` or `routed/1`.
    * `:target` and `:generation` (required) - the binding that the operator enabled.
      A submission for another one is refused.
    * `:state_directory` (required) - an existing directory that only the provider can
      reach. It holds the replay guard and the outcomes that ExOS does not have yet.
    * `:socket`, `:peers`, `:routed`, `:mode` - see `ExOS.Provider.Listener`.
    * `:streamed_bodies` - takes routed requests whose body is streamed and ends with a
      signed record, and names the most bytes that all of them together may have in the
      state directory. The disk must have that much room besides the receipts and outcomes.
      One that does not fit is refused with `storage_low`. Without this option all are
      refused, because no provider may take one before it passed upmaru/exos#71.
    * `:handler` - the `ExOS.Provider.Handler`, for a provider with operations.
    * `:options` - a term for the handler's context.
    * `:concurrency` - how many plans, submissions and lookups run at once, 32 by
      default. More are refused, not queued.
    * `:read_concurrency` - the same for reads, which have a limit of their own so that
      they cannot keep out submissions. 32 by default.
    * `:outcome_limit` and `:content_limit` - see `ExOS.Provider.Outcomes`.
    * `:name` - the prefix of the registered names, this module by default.
  """
  use Supervisor
  alias ExOS.Provider.{Drain, Follower, Listener, Outcomes, Receipts}

  def start_link(opts) do
    Supervisor.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "The name of a provider's `ExOS.Provider.Outcomes`."
  def outcomes(name \\ __MODULE__), do: Module.concat(name, Outcomes)

  @impl true
  def init(opts) do
    name = Keyword.get(opts, :name, __MODULE__)
    bundle = Keyword.fetch!(opts, :bundle)
    directory = Keyword.fetch!(opts, :state_directory)

    [observers, work, reads, receipts, open] =
      Enum.map([Observers, Work, Reads, Receipts, Open], &Module.concat(name, &1))

    config = %{
      bundle: bundle,
      binding: %{
        "provider" => bundle.manifest["provider"],
        "target" => Keyword.fetch!(opts, :target),
        "generation" => Keyword.fetch!(opts, :generation)
      },
      handler: opts[:handler],
      options: opts[:options],
      observers: observers,
      work: work,
      reads: reads,
      receipts: receipts,
      outcomes: outcomes(name),
      open: open
    }

    listener =
      opts
      |> Keyword.take([:socket, :peers, :routed, :mode])
      |> Keyword.merge(name: Module.concat(name, Listener), provider: config)
      |> Keyword.merge(
        if(limit = opts[:streamed_bodies], do: [uploads: {directory, limit}], else: [])
      )

    outcomes =
      [name: config.outcomes, directory: directory, observers: observers] ++
        for {option, name} <- [outcome_limit: :limit, content_limit: :content_limit],
            limit = opts[option],
            do: {name, limit}

    Supervisor.init(
      [
        {Registry, keys: :duplicate, name: observers},
        {Receipts, name: receipts, directory: directory, observers: observers},
        {Outcomes, outcomes},
        {Task.Supervisor, name: work, max_children: Keyword.get(opts, :concurrency, 32)},
        {Task.Supervisor, name: reads, max_children: Keyword.get(opts, :read_concurrency, 32)},
        {Registry, keys: :duplicate, name: open},
        {Listener, listener},
        # Stops before the listener and the store, which it needs.
        {Drain, open: open}
        # Last, so that nothing else restarts with it.
      ] ++ if(config.handler, do: [{Follower, config}], else: []),
      # A new replay guard must not serve work that the old one claimed.
      strategy: :rest_for_one
    )
  end
end
