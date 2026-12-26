defmodule ExOS.Journal.Reader do
  @moduledoc "Target-local metadata pages. Passing a cursor does not confer visibility."
  import Ecto.Query
  alias ExOS.Capability.Policy
  alias ExOS.{Executions, Journal, Repo}
  alias ExOS.Executions.Execution
  alias ExOS.Journal.{Cut, Entry, Projection, Signer, Writer}

  @window 64

  def page(a, cursor) do
    Writer.run(fn ->
      operator = Policy.audit_reader?(a)
      own = Executions.readable?(a)

      if operator or own, do: scan(a, operator, cursor), else: {:error, :forbidden}
    end)
  end

  def checkpoint(a) do
    if Policy.audit_reader?(a), do: Signer.issue(a.target), else: {:error, :forbidden}
  end

  defp scan(a, operator, cursor) do
    cut = Cut.current().sequence
    latest = Repo.aggregate(Entry, :max, :sequence) || 0
    from = max(cursor, cut)
    through = min(from + @window, latest)

    rows =
      Repo.all(
        from e in Entry,
          where: e.sequence > ^from and e.sequence <= ^through,
          order_by: e.sequence
      )

    entries =
      for entry <- rows, entry.target == a.target, visible?(a, operator, entry) do
        true = Journal.valid?(entry)
        Map.put(Journal.document(entry), "entry_hash", entry.entry_hash)
      end

    page = %{entries: entries, after: max(cursor, through), more: through < latest}
    # Tell a reader that resumes below the cut that entries it asked for are gone.
    {:ok, if(cursor < cut, do: Map.put(page, :pruned_through, cut), else: page)}
  end

  defp visible?(_, true, _), do: true

  defp visible?(a, false, entry) do
    with true <- entry.gateway == a.gateway and entry.principal == a.principal,
         %{"execution_id" => id} = metadata <- Journal.metadata(entry),
         false <- Map.has_key?(metadata, "approval_id"),
         %Execution{} = record <- Projection.checked(Execution, id) do
      record.principal == a.principal and record.gateway == a.gateway and
        record.target == a.target
    else
      _ -> false
    end
  end
end
