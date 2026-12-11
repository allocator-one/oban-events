defmodule ObanEvents.DispatchWorkerTest do
  use ExUnit.Case, async: true

  use Oban.Testing,
    repo: ObanEvents.Test.Repo,
    engine: Oban.Engines.Lite,
    notifier: Oban.Notifiers.PG

  import ExUnit.CaptureLog

  alias ObanEvents.DispatchWorker

  # Mock handler for testing
  defmodule TestHandler do
    @moduledoc false
    use ObanEvents.Handler

    def handle_event(:test_event, %Event{data: %{"action" => "success"}}) do
      send(self(), {:handler_called, :test_event, %{"action" => "success"}})
      :ok
    end

    def handle_event(:test_event, %Event{data: %{"action" => "error"}}) do
      send(self(), {:handler_called, :test_event, %{"action" => "error"}})
      {:error, :test_error}
    end

    def handle_event(:test_event, %Event{data: %{"action" => "raise"}}) do
      raise "Test exception"
    end

    def handle_event(:test_event, %Event{data: %{"action" => "success_with_result"}}) do
      send(self(), {:handler_called, :test_event, %{"action" => "success_with_result"}})
      {:ok, %{processed: true, count: 42}}
    end

    def handle_event(:test_event, %Event{data: %{"action" => "unexpected"}}) do
      send(self(), {:handler_called, :test_event, %{"action" => "unexpected"}})
      :unexpected_return_value
    end

    def handle_event(:test_event, %Event{data: %{"action" => "snooze"}}), do: {:snooze, 30}

    def handle_event(:test_event, %Event{data: %{"action" => "snooze_minutes"}}),
      do: {:snooze, {5, :minutes}}

    def handle_event(:test_event, %Event{data: %{"action" => "snooze_now"}}), do: {:snooze, 0}

    def handle_event(:test_event, %Event{data: %{"action" => "snooze_bad_unit"}}),
      do: {:snooze, {5, :microseconds}}

    def handle_event(:test_event, %Event{data: %{"action" => "snooze_negative"}}),
      do: {:snooze, -1}

    def handle_event(:test_event, %Event{data: %{"action" => "cancel"}}),
      do: {:cancel, :no_longer_needed}

    def handle_event(:test_event, %Event{data: %{"action" => "bare_error"}}) do
      send(self(), {:handler_called, :test_event, %{"action" => "bare_error"}})
      :error
    end

    def handle_event(_event, %Event{}), do: :ok
  end

  # The events module that emit names in every job's args
  defmodule TestEvents do
    @moduledoc false
    use ObanEvents

    @events %{test_event: [ObanEvents.DispatchWorkerTest.TestHandler]}

    @impl true
    def handle_exhausted(event_name, handler_module, _event, error) do
      send(self(), {:exhausted_called, event_name, handler_module, error})
      :ok
    end
  end

  describe "perform/1" do
    test "successfully processes event and calls handler" do
      job_args = %{
        "event_name" => "test_event",
        "handler_module" => "Elixir.ObanEvents.DispatchWorkerTest.TestHandler",
        "data" => %{"action" => "success"},
        "event_id" => UUIDv7.generate(),
        "idempotency_key" => UUIDv7.generate()
      }

      assert :ok = perform_job(DispatchWorker, job_args)

      assert_received {:handler_called, :test_event, %{"action" => "success"}}
    end

    test "returns error when handler returns error" do
      job_args = %{
        "event_name" => "test_event",
        "handler_module" => "Elixir.ObanEvents.DispatchWorkerTest.TestHandler",
        "data" => %{"action" => "error"},
        "event_id" => UUIDv7.generate(),
        "idempotency_key" => UUIDv7.generate()
      }

      log =
        capture_log(fn ->
          assert {:error, :test_error} = perform_job(DispatchWorker, job_args)
        end)

      assert log =~ "Event handler failed"
      assert_received {:handler_called, :test_event, %{"action" => "error"}}
    end

    test "handles handler exceptions gracefully" do
      job_args = %{
        "event_name" => "test_event",
        "handler_module" => "Elixir.ObanEvents.DispatchWorkerTest.TestHandler",
        "data" => %{"action" => "raise"},
        "event_id" => UUIDv7.generate(),
        "idempotency_key" => UUIDv7.generate()
      }

      assert_raise RuntimeError, "Test exception", fn ->
        perform_job(DispatchWorker, job_args)
      end
    end

    test "cancels a job with invalid arguments instead of retrying it" do
      # Missing required fields
      job_args = %{
        "handler_module" => "SomeHandler",
        "data" => %{}
      }

      log =
        capture_log(fn ->
          assert {:cancel, "Invalid job arguments" <> _} = perform_job(DispatchWorker, job_args)
        end)

      assert log =~ "DispatchWorker received invalid job arguments"
    end

    test "fails, so Oban retries, when the handler module doesn't exist" do
      job_args = %{
        "event_name" => "test_event",
        "handler_module" => "NonExistent.Handler.Module",
        "data" => %{},
        "event_id" => UUIDv7.generate(),
        "idempotency_key" => UUIDv7.generate()
      }

      # A node running newer code might have the module, so it's an ordinary
      # failure, which inline mode raises to the caller
      assert_raise UndefinedFunctionError, fn ->
        perform_job(DispatchWorker, job_args)
      end
    end

    test "handles {:ok, result} return value" do
      job_args = %{
        "event_name" => "test_event",
        "handler_module" => "Elixir.ObanEvents.DispatchWorkerTest.TestHandler",
        "data" => %{"action" => "success_with_result"},
        "event_id" => UUIDv7.generate(),
        "idempotency_key" => UUIDv7.generate()
      }

      assert :ok = perform_job(DispatchWorker, job_args)
      assert_received {:handler_called, :test_event, %{"action" => "success_with_result"}}
    end

    test "treats an unexpected return value as a failure" do
      job_args = %{
        "event_name" => "test_event",
        "handler_module" => "Elixir.ObanEvents.DispatchWorkerTest.TestHandler",
        "data" => %{"action" => "unexpected"},
        "event_id" => UUIDv7.generate(),
        "idempotency_key" => UUIDv7.generate()
      }

      log =
        capture_log(fn ->
          assert {:error, {:unexpected_return, :unexpected_return_value}} =
                   perform_job(DispatchWorker, job_args)
        end)

      assert log =~ "Event handler returned unexpected value"
      assert_received {:handler_called, :test_event, %{"action" => "unexpected"}}
    end

    test "re-raises a crash without calling handle_exhausted/4 before the last attempt" do
      log =
        capture_log(fn ->
          assert_raise RuntimeError, "Test exception", fn ->
            perform_job(DispatchWorker, job_args("raise"), attempt: 1, max_attempts: 3)
          end
        end)

      refute log =~ "exhausted all retry attempts"
      refute_received {:exhausted_called, _, _, _}
    end

    test "calls handle_exhausted/4 before re-raising a crash on the last attempt" do
      log =
        capture_log(fn ->
          assert_raise RuntimeError, "Test exception", fn ->
            perform_job(DispatchWorker, job_args("raise"), attempt: 3, max_attempts: 3)
          end
        end)

      assert log =~ "exhausted all retry attempts"
      refute log =~ "Failed to call custom handle_exhausted/4"

      assert_received {:exhausted_called, :test_event, ObanEvents.DispatchWorkerTest.TestHandler,
                       %RuntimeError{message: "Test exception"}}
    end

    test "passes a {:snooze, period} result through to Oban" do
      log =
        capture_log(fn ->
          assert {:snooze, 30} = perform_job(DispatchWorker, job_args("snooze"))

          assert {:snooze, {5, :minutes}} =
                   perform_job(DispatchWorker, job_args("snooze_minutes"))

          assert {:snooze, 0} = perform_job(DispatchWorker, job_args("snooze_now"))
        end)

      refute log =~ "Event handler returned unexpected value"
    end

    # Oban would record these jobs as completed, without retrying them
    test "treats a snooze with a unit Oban doesn't have as a failure" do
      log =
        capture_log(fn ->
          assert {:error, {:unexpected_return, {:snooze, {5, :microseconds}}}} =
                   perform_job(DispatchWorker, job_args("snooze_bad_unit"),
                     attempt: 1,
                     max_attempts: 3
                   )
        end)

      assert log =~ "Event handler returned unexpected value: {:snooze, {5, :microseconds}}"
      refute log =~ "Event snoozed"
      refute_received {:exhausted_called, _, _, _}
    end

    test "treats a snooze with a negative period as a failure" do
      log =
        capture_log(fn ->
          assert {:error, {:unexpected_return, {:snooze, -1}}} =
                   perform_job(DispatchWorker, job_args("snooze_negative"),
                     attempt: 1,
                     max_attempts: 3
                   )
        end)

      assert log =~ "Event handler returned unexpected value: {:snooze, -1}"
      refute log =~ "Event snoozed"
      refute_received {:exhausted_called, _, _, _}
    end

    test "calls handle_exhausted/4 for an invalid snooze on the last attempt" do
      capture_log(fn ->
        assert {:error, {:unexpected_return, {:snooze, -1}}} =
                 perform_job(DispatchWorker, job_args("snooze_negative"),
                   attempt: 3,
                   max_attempts: 3
                 )
      end)

      assert_received {:exhausted_called, :test_event, ObanEvents.DispatchWorkerTest.TestHandler,
                       {:unexpected_return, {:snooze, -1}}}
    end

    test "passes a {:cancel, reason} result through to Oban" do
      log =
        capture_log(fn ->
          assert {:cancel, :no_longer_needed} = perform_job(DispatchWorker, job_args("cancel"))
        end)

      assert log =~ "Event cancelled: test_event"
    end

    test "treats a bare :error return as a failure" do
      job_args = %{
        "event_name" => "test_event",
        "handler_module" => "Elixir.ObanEvents.DispatchWorkerTest.TestHandler",
        "data" => %{"action" => "bare_error"},
        "event_id" => UUIDv7.generate(),
        "idempotency_key" => UUIDv7.generate()
      }

      log =
        capture_log(fn ->
          assert {:error, {:unexpected_return, :error}} = perform_job(DispatchWorker, job_args)
        end)

      assert log =~ "Event handler returned unexpected value: :error"
      assert_received {:handler_called, :test_event, %{"action" => "bare_error"}}
    end
  end

  describe "Oban configuration" do
    test "accepts queue option" do
      changeset =
        DispatchWorker.new(
          %{
            "event_name" => "test",
            "handler_module" => "Test",
            "data" => %{}
          },
          queue: :custom_queue
        )

      assert changeset.changes.queue == "custom_queue"
    end

    test "accepts priority option" do
      changeset =
        DispatchWorker.new(
          %{
            "event_name" => "test",
            "handler_module" => "Test",
            "data" => %{}
          },
          priority: 0
        )

      assert changeset.changes.priority == 0
    end

    test "accepts max_attempts option" do
      changeset =
        DispatchWorker.new(
          %{
            "event_name" => "test",
            "handler_module" => "Test",
            "data" => %{}
          },
          max_attempts: 10
        )

      assert changeset.changes.max_attempts == 10
    end

    test "accepts all options together" do
      changeset =
        DispatchWorker.new(
          %{
            "event_name" => "test",
            "handler_module" => "Test",
            "data" => %{}
          },
          queue: :high_priority,
          max_attempts: 5,
          priority: 0
        )

      assert changeset.changes.queue == "high_priority"
      assert changeset.changes.priority == 0
      assert changeset.changes.max_attempts == 5
    end
  end

  defp job_args(action) do
    %{
      "event_name" => "test_event",
      "handler_module" => "Elixir.ObanEvents.DispatchWorkerTest.TestHandler",
      "events_module" => "Elixir.ObanEvents.DispatchWorkerTest.TestEvents",
      "data" => %{"action" => action},
      "event_id" => UUIDv7.generate(),
      "idempotency_key" => UUIDv7.generate()
    }
  end
end
