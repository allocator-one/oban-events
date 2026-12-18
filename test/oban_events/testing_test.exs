defmodule ObanEvents.TestingTest do
  use ExUnit.Case, async: true

  import ObanEvents.Testing

  alias ObanEvents.Event

  # Sends the test what it received, then returns what the data asks for
  defmodule ReturningHandler do
    @moduledoc false
    use ObanEvents.Handler

    @returns %{
      "ok" => :ok,
      "ok_tuple" => {:ok, :sent},
      "error" => {:error, :timeout},
      "cancel" => {:cancel, :gone},
      "snooze" => {:snooze, 30},
      "snooze_minutes" => {:snooze, {5, :minutes}},
      "snooze_now" => {:snooze, 0},
      "bad_unit_snooze" => {:snooze, {5, :microseconds}},
      "negative_snooze" => {:snooze, -1},
      "bare_error" => :error,
      "error_triple" => {:error, :smtp, :timeout},
      "nil" => nil,
      "struct" => %Oban.Job{id: 1}
    }

    @impl true
    def handle_event(event_name, %Event{data: data} = event) do
      send(self(), {:handled, event_name, event})

      case data["return"] do
        "raise" -> raise ArgumentError, "handler crashed"
        return -> Map.fetch!(@returns, return)
      end
    end
  end

  describe "perform_handler/4" do
    test "returns each documented return value" do
      for {return, expected} <- [
            {"ok", :ok},
            {"ok_tuple", {:ok, :sent}},
            {"error", {:error, :timeout}},
            {"cancel", {:cancel, :gone}},
            {"snooze", {:snooze, 30}},
            {"snooze_minutes", {:snooze, {5, :minutes}}},
            {"snooze_now", {:snooze, 0}}
          ] do
        assert expected == perform_handler(ReturningHandler, :user_created, %{"return" => return})
      end
    end

    test "calls the handler with the event name and an Event" do
      assert :ok = perform_handler(ReturningHandler, :user_created, %{"return" => "ok"})

      assert_received {:handled, :user_created, %Event{} = event}
      assert event.data == %{"return" => "ok"}
      assert is_binary(event.event_id)
      assert is_binary(event.idempotency_key)
      assert event.causation_id == nil
      assert event.correlation_id == nil
    end

    test "passes the options of build_event/2 on to the Event" do
      assert :ok =
               perform_handler(ReturningHandler, :user_created, %{"return" => "ok"},
                 event_id: "custom-event-id",
                 idempotency_key: "custom-idempotency-key",
                 causation_id: "parent-event-id",
                 correlation_id: "correlation-id"
               )

      assert_received {:handled, :user_created, event}
      assert event.event_id == "custom-event-id"
      assert event.idempotency_key == "custom-idempotency-key"
      assert event.causation_id == "parent-event-id"
      assert event.correlation_id == "correlation-id"
    end

    test "gives the handler the data as a job would, with string keys and JSON values" do
      data = %{return: :ok, user: %{id: 123, roles: [:admin]}, at: ~D[2026-01-02]}

      assert :ok = perform_handler(ReturningHandler, :user_created, data)

      assert_received {:handled, :user_created, event}

      assert event.data == %{
               "return" => "ok",
               "user" => %{"id" => 123, "roles" => ["admin"]},
               "at" => "2026-01-02"
             }
    end

    test "raises for data that can't be stored as JSON" do
      assert_raise Protocol.UndefinedError, fn ->
        perform_handler(ReturningHandler, :user_created, %{"return" => "ok", "pid" => self()})
      end

      refute_received {:handled, _, _}
    end

    for {return, received} <- [
          {"nil", "nil"},
          {"struct", "%Oban.Job{"},
          {"bare_error", ":error"},
          {"error_triple", "{:error, :smtp, :timeout}"},
          {"bad_unit_snooze", "{:snooze, {5, :microseconds}}"},
          {"negative_snooze", "{:snooze, -1}"}
        ] do
      # The period of a snooze is only checked on Oban 2.21.0 and later
      if return in ["bad_unit_snooze", "negative_snooze"] do
        @tag :needs_oban_2_21
      end

      test "fails when the handler returns #{received}" do
        error =
          assert_raise ExUnit.AssertionError, fn ->
            perform_handler(ReturningHandler, :user_created, %{"return" => unquote(return)})
          end

        assert error.message =~
                 "Expected ObanEvents.TestingTest.ReturningHandler.handle_event/2 to return one of"

        assert error.message =~ "- `{:cancel, reason}`"
        assert error.message =~ "Instead received:\n\n#{unquote(received)}"
      end
    end

    test "lets an exception from the handler reach the test" do
      assert_raise ArgumentError, "handler crashed", fn ->
        perform_handler(ReturningHandler, :user_created, %{"return" => "raise"})
      end
    end
  end

  describe "build_event/2" do
    test "builds event with generated IDs by default" do
      data = %{"user_id" => 123, "email" => "test@example.com"}

      event = build_event(data)

      assert %Event{} = event
      assert event.data == data
      assert is_binary(event.event_id)
      assert is_binary(event.idempotency_key)
      assert event.causation_id == nil
      assert event.correlation_id == nil
    end

    test "accepts custom metadata options" do
      data = %{"test" => "data"}

      event =
        build_event(data,
          event_id: "custom-event-id",
          idempotency_key: "custom-idempotency-key",
          causation_id: "parent-event-id",
          correlation_id: "correlation-id"
        )

      assert event.data == data
      assert event.event_id == "custom-event-id"
      assert event.idempotency_key == "custom-idempotency-key"
      assert event.causation_id == "parent-event-id"
      assert event.correlation_id == "correlation-id"
    end

    test "generates unique IDs for each call" do
      event1 = build_event(%{})
      event2 = build_event(%{})

      assert event1.event_id != event2.event_id
      assert event1.idempotency_key != event2.idempotency_key
    end

    test "gives atom keys back as string keys, at every level" do
      event = build_event(%{user_id: 123, profile: %{name: "Ann", tags: [%{id: 1}]}})

      assert event.data == %{
               "user_id" => 123,
               "profile" => %{"name" => "Ann", "tags" => [%{"id" => 1}]}
             }
    end

    test "gives an atom value back as a string" do
      event = build_event(%{"status" => :active, "roles" => [:admin, :owner]})

      assert event.data == %{"status" => "active", "roles" => ["admin", "owner"]}
    end

    test "gives a DateTime back as an ISO 8601 string" do
      event = build_event(%{"at" => ~U[2026-01-02 03:04:05Z]})

      assert event.data == %{"at" => "2026-01-02T03:04:05Z"}
    end

    test "returns string-keyed data that is already JSON unchanged" do
      data = %{
        "id" => 123,
        "price" => 9.5,
        "name" => "Ann",
        "active" => true,
        "deleted_at" => nil,
        "tags" => ["a", "b"],
        "address" => %{"city" => "Berlin", "lines" => []}
      }

      assert build_event(data).data == data
    end

    test "raises for data that can't be stored as JSON" do
      assert_raise Protocol.UndefinedError, fn -> build_event(%{"pid" => self()}) end
      assert_raise Protocol.UndefinedError, fn -> build_event(%{"pair" => {1, 2}}) end
    end

    test "works with empty data map" do
      event = build_event(%{})

      assert event.data == %{}
      assert is_binary(event.event_id)
    end
  end
end
