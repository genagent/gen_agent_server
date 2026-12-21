if Code.ensure_loaded?(Snodo.Server) do
  # Static, public output contracts. Reading them never touches server state.
  # A change to a described shape needs a new versioned URI, not an edit in place.
  defmodule GenAgentServer.MCP.Schemas.MonitorV1 do
    @moduledoc false
    use Snodo.Resource.Simple,
      uri: "gen-agent-server://schemas/monitor/v1",
      name: "monitor_output_schema_v1",
      title: "monitor output schema (v1)",
      description:
        "JSON Schema (2020-12) for the structuredContent of a successful monitor tool call, in admin and runner scope.",
      mime_type: "application/json"

    count = %{"type" => "integer", "minimum" => 0}
    age = %{"type" => ["integer", "null"], "minimum" => 0}
    backend_name_max = 64

    object = fn properties ->
      %{
        "type" => "object",
        "properties" => properties,
        "required" => properties |> Map.keys() |> Enum.sort(),
        "additionalProperties" => false
      }
    end

    job = fn status, extra ->
      %{
        "id" => %{"type" => "string"},
        "status" => %{"const" => status},
        "elapsed_ms" => Map.put(count, "description", "Time since submission."),
        "queue_ms" =>
          Map.put(count, "description", "Time from submission to dispatch, or to now if queued."),
        "event_count" => count,
        "last_event_age_ms" => Map.put(age, "description", "Null when no event time is known.")
      }
      |> Map.merge(extra)
      |> object.()
    end

    activity = %{
      "activity" => %{"enum" => ["waiting_for_first_event", "observed_activity"]}
    }

    job_backend = %{
      "backend" => %{
        "type" => ["string", "null"],
        "maxLength" => backend_name_max,
        "description" =>
          "Null when unknown, invalid UTF-8 or over #{backend_name_max} bytes. " <>
            "maxLength counts code points and is only an upper bound."
      }
    }

    queue_reason = %{
      "queue_reason" => %{
        "enum" => ["unavailable", "agent_busy", "global_limit", "backend_saturated", nil],
        "description" => "Null when no constraint is identified."
      }
    }

    configured_limit = %{
      "type" => ["number", "null"],
      "description" => "Configured numeric limit. Null when there is no numeric limit."
    }

    capacity =
      object.(%{
        "max_concurrent" => configured_limit,
        "max_pending" => configured_limit,
        "backends" => %{
          "type" => "array",
          "maxItems" => 20,
          "description" =>
            "Backends with a configured limit or running jobs, saturated first, then by name.",
          "items" =>
            object.(%{
              "backend" => %{
                "type" => "string",
                "maxLength" => backend_name_max,
                "description" =>
                  "At most #{backend_name_max} UTF-8 bytes. maxLength counts code points."
              },
              "running" => count,
              "max_concurrent" => configured_limit,
              "saturated" => %{"type" => "boolean"}
            })
        },
        "omitted_backends" =>
          Map.put(
            count,
            "description",
            "Backends left out by the 20-entry cap or because their name cannot be reported."
          )
      })

    snapshot = fn scope, jobs, extra ->
      %{
        "scope" => %{"const" => scope},
        "running" => count,
        "queued" => count,
        "oldest_queue_age_ms" => Map.put(age, "description", "Null when nothing is queued."),
        "active_jobs" => %{
          "type" => "array",
          "maxItems" => 50,
          "description" =>
            "The oldest running and queued jobs, oldest first, up to the limit argument (1-50, default 10).",
          "items" => %{"oneOf" => jobs}
        },
        "omitted_active_jobs" => count,
        "retained_terminal" =>
          object.(%{
            "completed" => count,
            "failed" => count,
            "cancelled" => count,
            "interrupted" => count
          })
      }
      |> Map.merge(extra)
      |> object.()
    end

    admin_jobs = [
      job.("queued", Map.merge(job_backend, queue_reason)),
      job.("running", Map.merge(job_backend, activity))
    ]

    runner_jobs = [job.("queued", %{}), job.("running", activity)]

    @schema %{
      "$schema" => "https://json-schema.org/draft/2020-12/schema",
      "$id" => "gen-agent-server://schemas/monitor/v1",
      "title" => "monitor output",
      "description" =>
        "structuredContent of a successful monitor call; tool errors (isError) are not covered. " <>
          "The shape follows the caller's access, and counts and jobs are limited to that scope.",
      "type" => "object",
      "oneOf" => [
        snapshot.("admin", admin_jobs, %{"capacity" => capacity}),
        snapshot.("runner", runner_jobs, %{})
      ]
    }

    @impl true
    def read(_params, _context), do: {:ok, @schema}
    def schema, do: @schema
  end

  defmodule GenAgentServer.MCP.Schemas.MonitorV2 do
    @moduledoc false
    use Snodo.Resource.Simple,
      uri: "gen-agent-server://schemas/monitor/v2",
      name: "monitor_output_schema_v2",
      title: "monitor output schema (v2)",
      description: "Monitor responses including lost jobs and admin job store health.",
      mime_type: "application/json"

    @impl true
    def read(_params, _context), do: {:ok, schema()}

    defp schema do
      schema = GenAgentServer.MCP.Schemas.MonitorV1.schema()
      count = %{"type" => "integer", "minimum" => 0}

      health = %{
        "type" => "object",
        "additionalProperties" => false,
        "required" => ~w(kind ok failures last_error_at queue),
        "properties" => %{
          "kind" => %{"enum" => ~w(memory file custom)},
          "ok" => %{"type" => "boolean"},
          "failures" => count,
          "queue" => count,
          "last_error_at" => %{"type" => ["string", "null"]}
        }
      }

      [admin, runner] =
        Enum.map(schema["oneOf"], fn scope ->
          update_in(
            scope,
            ["properties", "retained_terminal"],
            &require_property(&1, "lost", count)
          )
        end)

      %{
        schema
        | "$id" => definition().uri,
          "oneOf" => [require_property(admin, "job_store", health), runner]
      }
    end

    defp require_property(object, key, value) do
      object
      |> put_in(["properties", key], value)
      |> update_in(["required"], &[key | &1])
    end
  end

  defmodule GenAgentServer.MCP.Schemas.JobWaitManyV1 do
    @moduledoc false
    use Snodo.Resource.Simple,
      uri: "gen-agent-server://schemas/job_wait_many/v1",
      name: "job_wait_many_output_schema_v1",
      title: "job_wait_many output schema (v1)",
      description: "JSON Schema (2020-12) for the successful job_wait_many response.",
      mime_type: "application/json"

    @schema %{
      "$schema" => "https://json-schema.org/draft/2020-12/schema",
      "$id" => "gen-agent-server://schemas/job_wait_many/v1",
      "type" => "object",
      "required" => ["ok", "jobs"],
      "additionalProperties" => false,
      "properties" => %{
        "ok" => %{"const" => true},
        "jobs" => %{
          "type" => "array",
          "minItems" => 1,
          "maxItems" => 32,
          "description" =>
            "One snapshot per unique job ID in request order. Fields follow the caller's access and view.",
          "items" => %{
            "type" => "object",
            "required" => ["id", "status"],
            "properties" => %{
              "id" => %{"type" => "string"},
              "status" => %{
                "enum" => ~w(queued running completed failed cancelled interrupted lost)
              }
            }
          }
        }
      }
    }

    @impl true
    def read(_params, _context), do: {:ok, @schema}
  end

  defmodule GenAgentServer.MCP.Schemas.JobEventsV1 do
    @moduledoc false
    use Snodo.Resource.Simple,
      uri: "gen-agent-server://schemas/job_events/v1",
      name: "job_events_output_schema_v1",
      title: "job_events output schema (v1)",
      description: "JSON Schema (2020-12) for a successful job_events response.",
      mime_type: "application/json"

    @schema %{
      "$schema" => "https://json-schema.org/draft/2020-12/schema",
      "$id" => "gen-agent-server://schemas/job_events/v1",
      "type" => "object",
      "additionalProperties" => false,
      "required" => ~w(ok job_id status events cursor has_more gap),
      "properties" => %{
        "ok" => %{"const" => true},
        "job_id" => %{"type" => "string"},
        "status" => %{"enum" => ~w(queued running completed failed cancelled interrupted lost)},
        "events" => %{
          "type" => "array",
          "maxItems" => 64,
          "items" => %{
            "type" => "object",
            "additionalProperties" => false,
            "required" => ~w(kind received_at),
            "properties" => %{
              "kind" => %{
                "enum" =>
                  ~w(activity session text thinking tool_use tool_result usage result error)
              },
              "received_at" => %{"type" => "string", "format" => "date-time"}
            }
          }
        },
        "cursor" => %{"type" => "string"},
        "has_more" => %{"type" => "boolean"},
        "gap" => %{"type" => "boolean"}
      }
    }

    @impl true
    def read(_params, _context), do: {:ok, @schema}
  end

  defmodule GenAgentServer.MCP.Schemas.HistoryListV1 do
    @moduledoc false
    use Snodo.Resource.Simple,
      uri: "gen-agent-server://schemas/history_list/v1",
      name: "history_list_output_schema_v1",
      title: "history_list output schema (v1)",
      description: "JSON Schema (2020-12) for the local session catalog response.",
      mime_type: "application/json"

    @schema %{
      "$schema" => "https://json-schema.org/draft/2020-12/schema",
      "$id" => "gen-agent-server://schemas/history_list/v1",
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["ok", "sessions"],
      "properties" => %{
        "ok" => %{"const" => true},
        "sessions" => %{
          "type" => "array",
          "maxItems" => 100,
          "items" => %{
            "type" => "object",
            "additionalProperties" => false,
            "required" => ~w(provider session_id rollout_id project archived modified_at),
            "properties" => %{
              "provider" => %{"enum" => ["claude", "codex"]},
              "session_id" => %{"type" => "string"},
              "rollout_id" => %{"type" => ["string", "null"]},
              "project" => %{"type" => "string"},
              "archived" => %{"type" => "boolean"},
              "modified_at" => %{"type" => "string", "format" => "date-time"}
            }
          }
        }
      }
    }

    @impl true
    def read(_params, _context), do: {:ok, @schema}
  end

  defmodule GenAgentServer.MCP.Schemas.Index do
    @moduledoc false
    use Snodo.Resource.Simple,
      uri: "gen-agent-server://schemas",
      name: "output_schemas",
      title: "Tool output schemas",
      description: "Index of the versioned output schema resources, read on demand.",
      mime_type: "application/json"

    @impl true
    def read(_params, _context) do
      alias GenAgentServer.MCP.Schemas.{
        HistoryListV1,
        JobEventsV1,
        JobWaitManyV1,
        MonitorV1,
        MonitorV2
      }

      resources = [
        {"monitor", MonitorV1, 1},
        {"monitor", MonitorV2, 2},
        {"job_wait_many", JobWaitManyV1, 1},
        {"job_events", JobEventsV1, 1},
        {"history_list", HistoryListV1, 1}
      ]

      {:ok,
       %{
         "schemas" =>
           for {tool, module, version} <- resources do
             %{uri: uri, mime_type: mime_type} = module.definition()
             %{"tool" => tool, "version" => version, "uri" => uri, "mimeType" => mime_type}
           end
       }}
    end
  end
end
