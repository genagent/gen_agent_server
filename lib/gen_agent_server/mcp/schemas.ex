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
      %{uri: uri, mime_type: mime_type} = GenAgentServer.MCP.Schemas.MonitorV1.definition()

      {:ok,
       %{
         "schemas" => [
           %{"tool" => "monitor", "version" => 1, "uri" => uri, "mimeType" => mime_type}
         ]
       }}
    end
  end
end
