defmodule Selecto.Schema.ColumnTest do
  use ExUnit.Case, async: true

  alias Selecto.Schema.Column

  test "joined column label uses join config :name" do
    source = %{
      columns: %{
        party_name: %{type: :string}
      }
    }

    domain = %{
      name: "Shipment",
      joins: %{
        payload: %{name: "Payload"}
      },
      columns: %{}
    }

    columns = Column.configure_columns(:payload, [:party_name], source, domain)

    assert columns["payload.party_name"].name == "Payload: Party name"
  end

  test "joined column label uses join config name across atom/string join ids" do
    source = %{
      columns: %{
        party_name: %{type: :string}
      }
    }

    domain = %{
      name: "Shipment",
      joins: %{
        payload: %{"name" => "Payload"}
      },
      columns: %{}
    }

    columns = Column.configure_columns("payload", ["party_name"], source, domain)

    assert columns["payload.party_name"].name == "Payload: Party name"
  end

  test "joined column label prefers assigned name atoms over humanize fallback" do
    source = %{
      columns: %{
        party_name: %{type: :string}
      }
    }

    domain = %{
      name: "Shipment",
      joins: %{
        payload: %{name: :payload_label}
      },
      columns: %{}
    }

    columns = Column.configure_columns(:payload, [:party_name], source, domain)

    assert columns["payload.party_name"].name == "payload_label: Party name"
  end

  test "joined column label uses join config name when passed as domain context" do
    source = %{
      columns: %{
        party_name: %{type: :string}
      }
    }

    # This mirrors the join recursion path where configure_columns/4 receives
    # the join config itself, not the top-level domain map.
    join_config_domain = %{
      name: "Payload",
      columns: %{}
    }

    columns = Column.configure_columns(:parties, [:party_name], source, join_config_domain)

    assert columns["parties.party_name"].name == "Payload: Party name"
  end

  test "configured columns retain intrinsic analytical defaults" do
    source = %{
      columns: %{
        booked_at: %{type: :utc_datetime},
        hours: %{type: :integer}
      }
    }

    domain = %{
      name: "Booking",
      columns: %{
        booked_at: %{default_grouping: :month},
        hours: %{default_aggregate: :sum}
      }
    }

    columns = Column.configure_columns(:selecto_root, [:booked_at, :hours], source, domain)

    assert columns["booked_at"].default_grouping == :month
    assert columns["hours"].default_aggregate == :sum
  end
end
