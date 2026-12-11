defmodule ObanEvents.SnoozeCheck do
  @moduledoc false

  # Oban.Period and its is_valid_period/1 guard are documented from this
  # version on. 2.20.3 has them too, but as a private module
  @documented_since "2.21.0"

  @doc """
  Whether the installed Oban has a documented `Oban.Period.is_valid_period/1`.

  Called while ObanEvents compiles, to decide whether the period of a snooze
  can be checked and whether `Oban.Period.t()` can be used in specs. Both the
  version and the guard have to be there. If the version can't be read, the
  answer is no.
  """
  @spec enabled?() :: boolean()
  def enabled? do
    documented?(oban_version()) and Code.ensure_loaded?(Oban.Period) and
      macro_exported?(Oban.Period, :is_valid_period, 1)
  end

  defp documented?(nil), do: false

  defp documented?(version) do
    case Version.parse(version) do
      {:ok, parsed} -> Version.compare(parsed, @documented_since) != :lt
      :error -> false
    end
  end

  # Oban's modules are on the code path while ObanEvents compiles, but its
  # application may not be loaded yet, and Application.spec/2 returns nil
  # until it is
  defp oban_version do
    _ = Application.load(:oban)

    case Application.spec(:oban, :vsn) do
      nil -> nil
      vsn -> List.to_string(vsn)
    end
  end
end
