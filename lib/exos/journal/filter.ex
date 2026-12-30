defmodule ExOS.Journal.Filter do
  @moduledoc """
  Limits what a reader gets to one namespace of one target, or to what belongs to none there.

  It only takes away. `ExOS.Journal.Visibility` decides first who may read what. What a
  reader cannot see must not show in the answer either: not that a namespace exists, and
  not how much is in it. So only an operator, who sees everything on the target, skips what
  the filter leaves out (`through/4`).
  """
  import Ecto.Query, only: [from: 2, where: 3]

  alias ExOS.Journal.{Entry, Namespace, Visibility}
  alias ExOS.Repo

  # `namespace` is nil for what belongs to none. `untargeted` adds the entries without a target.
  @enforce_keys [:namespace, :target]
  defstruct [:namespace, :target, untargeted: false]

  @type t :: %__MODULE__{
          namespace: String.t() | nil,
          target: String.t() | nil,
          untargeted: boolean()
        }

  @doc "The filter that a request names. `-` asks for what belongs to no namespace."
  @spec new(String.t() | nil, String.t() | nil) :: {:ok, t() | nil} | {:error, :invalid_request}
  def new(nil, nil), do: {:ok, nil}
  def new("-", target) when target != "", do: {:ok, %__MODULE__{namespace: nil, target: target}}

  def new(name, target) do
    if Namespace.name?(name) and target != "",
      do: {:ok, %__MODULE__{namespace: name, target: target}},
      else: {:error, :invalid_request}
  end

  @doc """
  Fits the filter to the one target whose rows the reader gets, or to `:every` target. In
  the second case the request has to name one, because two targets can use the same name.
  """
  @spec resolve(t() | nil, String.t() | :every) :: {:ok, t() | nil} | {:error, :invalid_request}
  def resolve(nil, _), do: {:ok, nil}
  def resolve(%{target: target} = filter, :every) when is_binary(target), do: {:ok, filter}

  def resolve(%{target: named} = filter, target)
      when is_binary(target) and named in [nil, target],
      do: {:ok, %{filter | target: target}}

  def resolve(_, _), do: {:error, :invalid_request}

  @doc """
  Adds the entries without a target, which belong to the host, to a filter for what belongs
  to no namespace there. They cannot have a namespace, so another filter stays as it is.
  """
  @spec with_untargeted(t()) :: t()
  def with_untargeted(%{namespace: nil} = filter), do: %{filter | untargeted: true}
  def with_untargeted(filter), do: filter

  @doc "Limits a query whose first table has a target and a namespace, to rows with a target."
  @spec narrow(Ecto.Queryable.t(), t() | nil) :: Ecto.Queryable.t()
  def narrow(query, nil), do: query

  def narrow(query, %{target: target, namespace: nil}),
    do: where(query, [r], r.target == ^target and is_nil(r.namespace))

  def narrow(query, %{target: target, namespace: name}),
    do: where(query, [r], r.target == ^target and r.namespace == ^name)

  @doc "The journal entries of a query that the filter keeps, in the order of the journal."
  @spec entries(Ecto.Queryable.t(), t() | nil) :: [Entry.t()]
  def entries(query, %{untargeted: true} = filter) do
    # Two queries, because the index gives the order for one target only.
    untargeted = where(query, [e], is_nil(e.target) and is_nil(e.namespace))
    rows = Repo.all(narrow(query, filter)) ++ Repo.all(untargeted)
    Enum.sort_by(rows, & &1.sequence)
  end

  def entries(query, filter), do: Repo.all(narrow(query, filter))

  @doc "Whether the filter keeps this row, which has a target."
  @spec keeps?(t() | nil, %{target: String.t() | nil, namespace: String.t() | nil}) :: boolean()
  def keeps?(nil, _), do: true
  def keeps?(filter, row), do: row.target == filter.target and row.namespace == filter.namespace

  @doc """
  The last sequence of the page after `from`. A page covers `window` entries. For an operator
  with a filter these are entries that it keeps, however many others are between them. For
  anybody else they are all entries, or the end of the page would tell of ones they cannot see.
  """
  @spec through(t() | nil, Visibility.t(), {non_neg_integer(), non_neg_integer()}, pos_integer()) ::
          non_neg_integer()
  def through(%__MODULE__{} = filter, %{operator: true}, {from, latest}, window) do
    kept =
      from e in Entry,
        where: e.sequence > ^from,
        order_by: e.sequence,
        limit: ^window,
        select: struct(e, [:sequence])

    case kept |> entries(filter) |> Enum.at(window - 1) do
      nil -> latest
      last -> last.sequence
    end
  end

  def through(_, _, {from, latest}, window), do: min(from + window, latest)
end
