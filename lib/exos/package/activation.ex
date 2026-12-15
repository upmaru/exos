defmodule ExOS.Package.Activation do
  @moduledoc false

  # One writer per private profile. An atomic symlink creation records the
  # intended switch before any staging. Its text is data, never a path to follow.
  alias ExOS.Package.Profile
  alias ExOS.UUIDv7

  def run(base, candidate, kind, correlation, prepare) do
    root = candidate.state.root
    intent = Enum.join([base, candidate.generation, kind, correlation], ":")

    with {:ok, ^correlation} <- UUIDv7.cast(correlation),
         :ok <- File.ln_s(intent, Path.join(root, "pending")) do
      publish(root, base, candidate, correlation, prepare)
    else
      _ -> {:error, :unavailable}
    end
  end

  defp publish(root, base, candidate, correlation, prepare) do
    destination = candidate.generation
    next = Path.join(root, "next-" <> correlation)

    with :ok <- prepare.(staging(root, correlation)),
         :ok <- File.ln_s(destination, next),
         :ok <- switch(root, next, base, candidate, correlation) do
      # The rename committed. Cleanup failure must never imply no effect.
      case File.rm(Path.join(root, "pending")) do
        :ok -> {:ok, destination}
        _ -> {:error, :failed}
      end
    else
      _ -> abort(root, base)
    end
  end

  defp abort(root, base) do
    case File.read_link(Path.join(root, "current")) do
      {:ok, ^base} ->
        reconcile(root, base)
        {:error, :unavailable}

      _ ->
        {:error, :failed}
    end
  end

  defp switch(root, next, base, candidate, correlation) do
    current = Path.join(root, "current")
    event(:prepared, correlation)

    destination = candidate.generation

    with {:ok, ^candidate} <- Profile.retained(candidate.state, destination),
         {:ok, ^destination} <- File.read_link(next),
         {:ok, ^base} <- File.read_link(current),
         :ok <- File.rename(next, current) do
      event(:published, correlation)
    else
      _ -> :error
    end
  end

  # Called under the writer lock after validating the observed link farm.
  # If current points anywhere else, preserve all evidence and refuse writes.
  def reconcile(root, observed) do
    case pending(root) do
      :none ->
        :ok

      {:ok, base, destination, kind, correlation} when observed in [base, destination] ->
        outcome = if observed == base, do: :aborted, else: :committed

        with :ok <- discard(root, observed, destination, kind, correlation),
             :ok <- unlink(Path.join(root, "next-" <> correlation)),
             :ok <- File.rm(Path.join(root, "pending")) do
          event(outcome, correlation)
        else
          _ -> {:error, :unavailable}
        end

      _ ->
        {:error, :unavailable}
    end
  end

  # A complete but unpublished new directory is not a rollback target. A
  # previously retained destination remains valid on both sides of a switch.
  def visible?(root, id) do
    case pending(root) do
      {:ok, _, ^id, "new", _} -> File.read_link(Path.join(root, "current")) == {:ok, id}
      :invalid -> false
      _ -> true
    end
  end

  defp discard(root, observed, destination, "new", correlation) when observed != destination do
    stage = staging(root, correlation)

    # Move the unpublished directory back to staging before cleaning it. A
    # second interruption can resume cleanup without exposing partial entries.
    with :ok <- unstage(Path.join(root, destination), stage),
         {:ok, _} <- File.rm_rf(stage) do
      :ok
    end
  end

  defp discard(_, _, _, _, _), do: :ok

  defp unstage(path, stage) do
    case File.lstat(path) do
      {:error, :enoent} -> :ok
      {:ok, %{type: :directory}} -> File.rename(path, stage)
      _ -> :error
    end
  end

  defp unlink(path) do
    case File.rm(path) do
      {:error, :enoent} -> :ok
      result -> result
    end
  end

  defp pending(root) do
    case File.read_link(Path.join(root, "pending")) do
      {:error, :enoent} -> :none
      {:ok, intent} -> parse(intent)
      _ -> :invalid
    end
  end

  defp parse(intent) do
    with [base, destination, kind, correlation] <- String.split(intent, ":"),
         true <- base != destination and kind in ["new", "retained"],
         true <- Regex.match?(~r/\A[0-9a-f]{64}\z/, base),
         true <- Regex.match?(~r/\A[0-9a-f]{64}\z/, destination),
         {:ok, ^correlation} <- UUIDv7.cast(correlation) do
      {:ok, base, destination, kind, correlation}
    else
      _ -> :invalid
    end
  end

  defp staging(root, correlation), do: Path.join(root, "staging-" <> correlation)

  defp event(phase, correlation) do
    :telemetry.execute([:exos, :package, :activation, phase], %{count: 1}, %{
      correlation_id: correlation
    })
  end
end
