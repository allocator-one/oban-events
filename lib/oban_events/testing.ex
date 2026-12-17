defmodule ObanEvents.Testing do
  @moduledoc """
  Test helpers for ObanEvents handlers.

  `perform_handler/4` runs a handler the way a job would and checks what it
  returns. `build_event/2` creates an Event struct without needing to
  manually construct all metadata fields.

  Both give the handler the data as a job would. A job's arguments are
  stored as JSON, so atom keys and atom values arrive as strings, a
  `DateTime` as an ISO 8601 string, and so on.

  The JSON library is the one Oban's own testing modes use: Elixir's `JSON`
  on Elixir 1.18 and later, otherwise Jason. In production the arguments are
  encoded by the library configured for your database adapter, often Jason
  by default. So a struct that implements only `Jason.Encoder` raises here
  although it would encode in production. Oban's inline testing mode and
  `Oban.Testing.perform_job/3` recode the same way, so a test that emits the
  event raises too. Deriving `JSON.Encoder` as well fixes both.

  ## Usage

      defmodule MyApp.EmailHandlerTest do
        use ExUnit.Case
        import ObanEvents.Testing

        test "sends welcome email" do
          assert :ok =
                   perform_handler(MyApp.EmailHandler, :user_created, %{
                     user_id: 123,
                     email: "test@example.com"
                   })
        end
      end

  `perform_handler/4` is stricter than production, as `Oban.Testing.perform_job/3`
  is for workers. A handler that returns something it shouldn't, such as the
  struct from a `Repo.insert!` on its last line, fails the test.

  ## Options

  Both functions let you override any metadata field:

      event = build_event(
        %{"user_id" => 123},
        event_id: "custom-event-id",
        causation_id: "parent-event-id",
        correlation_id: "correlation-id"
      )
  """

  import ExUnit.Assertions, only: [assert: 2]

  alias ObanEvents.DispatchWorker
  alias ObanEvents.Event

  @doc """
  Runs a handler for an event as a job would, and asserts that it returns a
  documented value.

  It does what happens between `emit` and the handler:

  - An `ObanEvents.Event` is built with `build_event/2`, which takes the same
    `opts`. It encodes `data` to JSON and decodes it again, as a job's
    arguments are, so atom keys and atom values arrive as strings. Data that
    can't be encoded raises.
  - `handler.handle_event(event_name, event)` is called.

  The result is returned if it is one a handler may return: `:ok`,
  `{:ok, value}`, `{:error, reason}`, `{:cancel, reason}`, or
  `{:snooze, period}` with a period Oban accepts (checked on Oban 2.21.0 and
  later, as in production). Anything else fails the test, including values
  that production only logs. If the handler raises, the exception reaches
  the test.

  ## Examples

      test "sends the welcome email" do
        assert :ok = perform_handler(MyApp.EmailHandler, :user_created, %{user_id: 123})
      end

      test "asks for a retry when the mailer is down" do
        assert {:error, :timeout} =
                 perform_handler(MyApp.EmailHandler, :user_created, %{user_id: 123},
                   correlation_id: "signup-42"
                 )
      end
  """
  @spec perform_handler(module(), atom(), map(), keyword()) ::
          :ok
          | {:ok, any()}
          | {:error, any()}
          | {:snooze, ObanEvents.Handler.snooze_period()}
          | {:cancel, any()}
  def perform_handler(handler, event_name, data, opts \\ [])
      when is_atom(handler) and is_atom(event_name) and is_map(data) and is_list(opts) do
    event = build_event(data, opts)
    result = handler.handle_event(event_name, event)

    assert documented_return?(result), """
    Expected #{inspect(handler)}.handle_event/2 to return one of

      - `:ok`
      - `{:ok, value}`
      - `{:error, reason}`
      - `{:snooze, period}`, with a period Oban accepts
      - `{:cancel, reason}`

    Instead received:

    #{inspect(result, pretty: true)}
    """

    result
  end

  defp documented_return?(:ok), do: true
  defp documented_return?({:ok, _value}), do: true
  defp documented_return?({:error, _reason}), do: true
  defp documented_return?({:cancel, _reason}), do: true
  # The worker's own check, so a test and production can't disagree
  defp documented_return?({:snooze, period}), do: DispatchWorker.valid_snooze_period?(period)
  defp documented_return?(_other), do: false

  @doc """
  Builds an Event struct for testing.

  Automatically generates `event_id` and `idempotency_key` if not provided.
  Sets `causation_id` and `correlation_id` to `nil` by default.

  `data` is encoded to JSON and decoded again, as a job's arguments are, so
  the event holds what a handler receives in production: string keys, atoms
  as strings, a `DateTime` as an ISO 8601 string. Data that JSON can't
  encode, such as a PID or a tuple, raises, and so does a struct that
  implements only `Jason.Encoder` when Elixir's `JSON` is used (see the
  module docs).

  ## Examples

      iex> event = build_event(%{user_id: 123, status: :active})
      %Event{
        data: %{"user_id" => 123, "status" => "active"},
        event_id: "01933b7e-...",
        idempotency_key: "01933b7e-...",
        causation_id: nil,
        correlation_id: nil
      }

      iex> event = build_event(%{"user_id" => 123},
            causation_id: "parent-event",
            correlation_id: "corr-123"
          )
      %Event{
        data: %{"user_id" => 123},
        event_id: "01933b7e-...",
        idempotency_key: "01933b7e-...",
        causation_id: "parent-event",
        correlation_id: "corr-123"
      }
  """
  @spec build_event(map(), keyword()) :: Event.t()
  def build_event(data, opts \\ []) when is_map(data) do
    %Event{
      data: json_recode(data),
      event_id: Keyword.get(opts, :event_id, UUIDv7.generate()),
      idempotency_key: Keyword.get(opts, :idempotency_key, UUIDv7.generate()),
      causation_id: Keyword.get(opts, :causation_id),
      correlation_id: Keyword.get(opts, :correlation_id)
    }
  end

  # The library Oban recodes job arguments with in its testing and inline
  # modes. Since 2.19.0 that is Elixir's JSON where it exists (Elixir 1.18 and
  # later) and Jason otherwise. Before 2.19.0 it is Jason, which those
  # versions depend on. Oban.JSON, which makes that choice, is private to
  # Oban, so the choice is repeated here.
  #
  # It is made at runtime, so adding Jason later works without recompiling
  # ObanEvents, which doesn't depend on Jason. The functions are called with
  # apply/3 because a direct mod.encode!() call makes Elixir 1.20 infer that
  # mod may be Jason and warn that Jason is undefined when it isn't installed
  defp json_recode(data) do
    mod =
      cond do
        Code.ensure_loaded?(Oban.JSON) and Code.ensure_loaded?(JSON) -> JSON
        Code.ensure_loaded?(Jason) -> Jason
        true -> raise "ObanEvents.Testing needs a JSON library: add :jason to your dependencies"
      end

    # credo:disable-for-next-line Credo.Check.Refactor.Apply
    encoded = apply(mod, :encode!, [data])
    # credo:disable-for-next-line Credo.Check.Refactor.Apply
    apply(mod, :decode!, [encoded])
  end
end
