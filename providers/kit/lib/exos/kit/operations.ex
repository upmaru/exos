defmodule ExOS.Kit.Operations do
  @moduledoc false
  # Plans, submissions, receipts and reads, after the envelope was checked.
  alias ExOS.Kit
  alias ExOS.Kit.{Bundle, Context, Envelope, Receipts, Work}

  # The body of a plan request and of a read.
  @request ~w(contract_version generation input operation_id provider target)
  # The body of a question about the usage, which has no input.
  @usage @request -- ["input"]
  @submission ~w(contract_version execution_id generation guard operation_id plan policy provider restricted step_id target)
  @max_restricted 256
  @max_result 524_288
  @max_usage 262_144
  # The longest that a lookup without a caller may take. Its connection can stall just when
  # the work ends. Incus forgets the end after five seconds, so the next lookup, which
  # follows after a pause of one second, has to start before that.
  @follow_ms 3_000

  def plan(config, envelope, body) do
    with {:ok, _} <- requested(config, body, &planned/1), do: prepare(config, envelope, body)
  end

  # Nothing here touches the receipts, so a read leaves the state directory as it was.
  def read(config, envelope, body) do
    with {:ok, operation} <- requested(config, body, &read_only/1),
         do: run_read(config, envelope, operation, body)
  end

  defp run_read(config, envelope, operation, body) do
    context = context(config, envelope)

    only_reads(config, envelope, fn ->
      read_answer(operation, config.handler.read(body["operation_id"], body["input"], context))
    end)
  end

  defp only_reads(config, envelope, fun) do
    left = Envelope.remaining(envelope)

    case Work.run(config.reads, left, fn -> Work.within(left, fun) end) do
      {:ok, {:ok, answer}} -> answer
      {:ok, {:error, :timeout}} -> {:error, :deadline_exceeded}
      {:error, :busy} -> {:error, :busy}
      _ -> {:error, :provider_failed}
    end
  end

  # The size is that of the result's JSON, which is what ExOS reads.
  defp read_answer(operation, {:ok, result}) do
    with {:ok, result} <- json(result, operation.max_read),
         true <- Bundle.valid?(operation, :result, result) do
      {:ok, %{"result" => result}}
    else
      {:error, :result_too_large} -> {:error, :result_too_large}
      _ -> {:error, :provider_failed}
    end
  end

  defp read_answer(_, {:error, refusal}), do: refused(:read_refused, refusal)
  defp read_answer(_, _), do: {:error, :provider_failed}

  defp refused(kind, refusal) do
    case refusal(refusal) do
      nil -> {:error, :provider_failed}
      refusal -> {:error, kind, %{"refusal" => refusal}}
    end
  end

  # It only reads, so it has the limit of the reads and cannot keep out submissions.
  def usage(config, envelope, body) do
    with :ok <- shape(body, @usage, []),
         :ok <- binding(config, body),
         {:ok, operation} <- operation(config, body),
         :ok <- planned(operation),
         :ok <- counts(config.handler) do
      context = context(config, envelope)
      count = fn -> usage_answer(config.handler.usage(body["operation_id"], context)) end
      only_reads(config, envelope, count)
    end
  end

  # A provider without the callback answers as one from before this route.
  defp counts(handler) do
    if Code.ensure_loaded?(handler) and function_exported?(handler, :usage, 2),
      do: :ok,
      else: {:error, :not_found}
  end

  # Core checks the counts themselves, and uses none of them if one does not fit.
  defp usage_answer({:ok, usage}) do
    case json(usage, @max_usage) do
      {:ok, %{"namespaces" => %{}, "free" => _} = usage} when map_size(usage) == 2 -> {:ok, usage}
      {:error, :result_too_large} -> {:error, :result_too_large}
      _ -> {:error, :provider_failed}
    end
  end

  defp usage_answer({:error, refusal}), do: refused(:usage_refused, refusal)
  defp usage_answer(_), do: {:error, :provider_failed}

  # The operation of a plan request or a read, if `kind` allows it on that route.
  defp requested(config, body, kind) do
    with :ok <- shape(body, @request, ["input"]),
         :ok <- binding(config, body),
         {:ok, operation} <- operation(config, body),
         :ok <- kind.(operation) do
      if Bundle.valid?(operation, :input, body["input"]),
        do: {:ok, operation},
        else: {:error, :invalid_input}
    end
  end

  defp planned(%{max_read: nil}), do: :ok
  defp planned(_), do: {:error, :read_only_operation}

  defp read_only(%{max_read: nil}), do: {:error, :plan_required}
  defp read_only(_), do: :ok

  defp prepare(config, envelope, body) do
    id = body["operation_id"]
    context = context(config, envelope)
    left = Envelope.remaining(envelope)

    prepare = fn ->
      case config.handler.prepare(id, body["input"], context) do
        {:ok, prepared} -> exact(config, id, prepared)
        {:error, refusal} -> {:error, refusal(refusal)}
      end
    end

    # The guard is read first. If the provider restarts while it plans, the plan names
    # a guard that is already gone, and its submission is refused.
    guard = Receipts.guard(config.receipts)

    case Work.run(config.work, left, fn -> Work.within(left, prepare) end) do
      {:ok, {:ok, {:ok, prepared}}} -> {:ok, Map.put(prepared, "guard", guard)}
      {:ok, {:ok, {:error, %{} = refusal}}} -> {:error, :plan_refused, %{"refusal" => refusal}}
      {:ok, {:error, :timeout}} -> {:error, :deadline_exceeded}
      {:error, :busy} -> {:error, :busy}
      _ -> {:error, :provider_failed}
    end
  end

  # The digest must still fit after the plan went through ExOS as JSON.
  defp exact(config, id, %{plan: plan, digest: digest, effects: effects} = prepared) do
    with {:ok, %{} = plan} <- json(plan),
         {:ok, %{} = effects} <- json(effects),
         {:ok, preview} <- preview(prepared),
         true <- Kit.digest?(digest) and digest == config.handler.digest(id, plan) do
      {:ok, Map.merge(preview, %{"plan" => plan, "digest" => digest, "effects" => effects})}
    end
  end

  # Without one the answer has no `preview`, and ExOS asks nobody to approve the plan.
  defp preview(%{preview: preview}),
    do: with({:ok, %{} = preview} <- json(preview), do: {:ok, %{"preview" => preview}})

  defp preview(_), do: {:ok, %{}}

  def submit(_config, %{plan_digest: nil}, _body), do: {:error, :missing_plan_digest}

  def submit(config, envelope, body) do
    with :ok <- shape(body, @submission, ["plan", "restricted"]),
         true <- is_map(body["plan"]) || {:error, :invalid_request},
         {:ok, restricted} <- restricted(body["restricted"]),
         :ok <- binding(config, body),
         {:ok, operation} <- operation(config, body),
         :ok <- planned(operation),
         :ok <- admitted(config, envelope, body) do
      context = %{
        context(config, envelope)
        | execution_id: body["execution_id"],
          step_id: body["step_id"],
          policy: body["policy"],
          restricted: restricted
      }

      run(config, envelope, Map.put(body, "plan_digest", envelope.plan_digest), context)
    end
  end

  # The claim is made in the worker, so a provider that is busy claims nothing.
  defp run(config, envelope, submission, context) do
    work = fn ->
      case Receipts.claim(config.receipts, submission, submission["guard"]) do
        {:claimed, receipt} -> {:ok, once(config, envelope, submission, context, receipt)}
        {:existing, receipt} -> {:ok, receipt}
        error -> error
      end
    end

    case Work.run(config.work, Envelope.remaining(envelope), work) do
      {:ok, {:ok, receipt}} -> {:ok, %{"receipt" => receipt}}
      {:ok, error} -> error
      {:error, :busy} -> {:error, :busy}
      # The work may have started. Its receipt says how far it came.
      {:error, _} -> stored(config, Receipts.id(context.execution_id, context.step_id))
    end
  end

  # The only place that submits. It runs once for each claimed receipt.
  defp once(config, envelope, submission, context, receipt) do
    id = submission["operation_id"]

    submit = fn ->
      config.handler.submit(id, submission["plan"], submission["plan_digest"], context)
    end

    changes =
      case Envelope.remaining(envelope) do
        0 ->
          expired = %{kind: "deadline_exceeded", message: "the deadline passed before submission"}
          %{stage: "not_submitted", error: refusal(expired)}

        left ->
          case Work.within(left, submit) do
            {:ok, outcome} -> outcome(config, id, outcome)
            {:error, reason} -> indeterminate(Atom.to_string(reason), nil)
          end
      end

    case Receipts.record(config.receipts, receipt["id"], changes) do
      {:ok, receipt} ->
        receipt

      # ExOS still gets what happened. The stored receipt can only say indeterminate.
      {:error, _} ->
        Map.merge(receipt, Map.new(changes, fn {key, value} -> {Atom.to_string(key), value} end))
    end
  end

  defp outcome(config, id, {:completed, ref, result}) do
    with {:ok, result} <- json(result),
         true <- Bundle.valid?(config.bundle.operations[id], :result, result) do
      %{stage: "completed", native_ref: native_ref(ref), result: result}
    else
      _ -> indeterminate("invalid_result", ref)
    end
  end

  defp outcome(_, _, {:accepted, ref}) do
    case native_ref(ref) do
      nil -> indeterminate("invalid_result", nil)
      ref -> %{stage: "accepted", native_ref: ref}
    end
  end

  defp outcome(_, _, {:not_submitted, refusal}) do
    case refusal(refusal) do
      nil -> indeterminate("invalid_result", nil)
      refusal -> %{stage: "not_submitted", error: refusal}
    end
  end

  defp outcome(_, _, {:indeterminate, ref}), do: indeterminate("unknown_outcome", ref)
  defp outcome(_, _, _), do: indeterminate("invalid_result", nil)

  defp indeterminate(kind, ref) do
    %{
      stage: "indeterminate",
      native_ref: native_ref(ref),
      error: %{"kind" => kind, "message" => "the backend may have accepted the submission"}
    }
  end

  def receipt(config, envelope, id) do
    with {:ok, receipt} <- Receipts.fetch(config.receipts, id) do
      if receipt["stage"] in ["accepted", "indeterminate"] and receipt["native_ref"] != nil and
           same_binding?(config, receipt),
         do: observe(config, envelope, receipt),
         else: {:ok, %{"receipt" => receipt}}
    end
  end

  # Under another binding or contract, the answer could be about other work, or have
  # another meaning. Such a receipt stays as it is.
  def same_binding?(config, receipt) do
    Map.take(receipt, ~w(target generation)) == Map.take(config.binding, ~w(target generation)) and
      match?({:ok, _}, operation(config, receipt))
  end

  defp observe(config, envelope, receipt) do
    left = Envelope.remaining(envelope)

    found =
      with {:ok, found} <-
             Work.run(config.work, left, fn -> look_up(config, envelope, receipt) end),
           do: found

    case observed(config, receipt, found) do
      nil ->
        {:ok, %{"receipt" => receipt}}

      changes ->
        with {:ok, receipt} <- Receipts.record(config.receipts, receipt["id"], changes),
             do: {:ok, %{"receipt" => receipt}}
    end
  end

  @doc """
  What the provider's own lookup changes about a receipt, or `nil`. It does not count
  against the limit on work, so that long operations cannot keep out submissions.
  """
  def follow(config, receipt) do
    deadline = System.system_time(:millisecond) + @follow_ms
    envelope = %Envelope{request_id: "follow", deadline: deadline}
    observed(config, receipt, look_up(config, envelope, receipt))
  end

  # Asks the backend about the native reference.
  defp look_up(config, envelope, receipt) do
    context = %{
      context(config, envelope)
      | execution_id: receipt["execution_id"],
        step_id: receipt["step_id"]
    }

    Work.within(Envelope.remaining(envelope), fn ->
      config.handler.lookup(receipt["operation_id"], receipt["native_ref"], context)
    end)
  end

  # Whatever went wrong while asking leaves the receipt as it was.
  defp observed(config, %{"native_ref" => ref, "stage" => stage} = receipt, found) do
    changes =
      case found do
        {:ok, {:completed, result}} ->
          outcome(config, receipt["operation_id"], {:completed, ref, result})

        {:ok, :running} ->
          %{stage: "accepted"}

        {:ok, :unknown} ->
          indeterminate("unknown_outcome", ref)

        _ ->
          nil
      end

    if changes && changes.stage != stage, do: changes
  end

  defp stored(config, id) do
    case Receipts.fetch(config.receipts, id) do
      {:ok, receipt} -> {:ok, %{"receipt" => receipt}}
      # Nothing was claimed, and the deadline keeps a late claim from submitting.
      {:error, :not_found} -> {:error, :provider_failed}
      {:error, _} -> {:error, :outcome_unknown}
    end
  end

  # Exactly these keys, and an identifier in each one that is not listed as other.
  defp shape(%{} = body, keys, other) do
    if Enum.sort(Map.keys(body)) == keys and
         Enum.all?(keys -- other, &Kit.identifier?(body[&1])),
       do: :ok,
       else: {:error, :invalid_request}
  end

  defp shape(_, _, _), do: {:error, :invalid_request}

  defp binding(config, body) do
    if Map.take(body, ~w(provider target generation)) == config.binding,
      do: :ok,
      else: {:error, :binding_mismatch}
  end

  defp operation(config, %{"operation_id" => id, "contract_version" => version}) do
    case config.bundle.operations do
      %{^id => %{version: ^version} = operation} ->
        {:ok, operation}

      %{^id => %{version: supported}} ->
        {:error, :unsupported_contract, %{"supported" => [supported]}}

      _ ->
        {:error, :unknown_operation}
    end
  end

  # ExOS names the digest that it admitted. The plan must have that digest here too.
  defp admitted(config, envelope, body) do
    digest = fn -> config.handler.digest(body["operation_id"], body["plan"]) end

    case Work.within(Envelope.remaining(envelope), digest) do
      {:ok, digest} when digest == envelope.plan_digest -> :ok
      {:error, :timeout} -> {:error, :deadline_exceeded}
      _ -> {:error, :plan_not_admitted}
    end
  end

  defp restricted(items) when is_list(items) and length(items) <= @max_restricted do
    items
    |> Enum.reduce_while([], fn
      %{"kind" => "config", "name" => name} = item, all
      when map_size(item) == 2 and is_binary(name) ->
        {:cont, [{:config, name} | all]}

      %{"kind" => "device", "name" => name} = item, all
      when map_size(item) == 2 and is_binary(name) ->
        {:cont, [{:device, name} | all]}

      _, _ ->
        {:halt, :error}
    end)
    |> case do
      :error -> {:error, :invalid_request}
      restricted -> {:ok, Enum.reverse(restricted)}
    end
  end

  defp restricted(_), do: {:error, :invalid_request}

  defp refusal(%{kind: kind, message: message}) when is_binary(kind) and is_binary(message) do
    if String.valid?(kind) and String.valid?(message),
      do: %{"kind" => String.slice(kind, 0, 64), "message" => String.slice(message, 0, 1_024)}
  end

  defp refusal(_), do: nil

  # What a handler returned, as the JSON that ExOS will read.
  defp json(value, limit \\ @max_result) do
    case Jason.encode(value) do
      {:ok, text} when byte_size(text) <= limit -> Jason.decode(text)
      {:ok, _} -> {:error, :result_too_large}
      {:error, _} -> :error
    end
  rescue
    # A tuple or a process ID has no JSON form.
    Protocol.UndefinedError -> :error
  end

  defp native_ref(ref) when is_map(ref) do
    case json(ref) do
      {:ok, ref} -> ref
      _ -> nil
    end
  end

  defp native_ref(_), do: nil

  defp context(config, envelope) do
    %Context{
      request_id: envelope.request_id,
      deadline: envelope.deadline,
      target: config.binding["target"],
      generation: config.binding["generation"],
      options: config.options
    }
  end
end
