# Summarize bake-off runs as markdown tables.
#
#   mix run scripts/report.exs -- runs/headless-*.json runs/tui-*.json

files = Enum.reject(System.argv(), &(&1 == "--"))

runs =
  Enum.map(files, fn f ->
    d = f |> File.read!() |> JSON.decode!()
    Map.put(d, "file", Path.basename(f))
  end)

pct = fn
  [], _ ->
    nil

  xs, p ->
    s = Enum.sort(xs)
    Enum.at(s, min(length(s) - 1, round(p * (length(s) - 1))))
end

ms = fn
  nil -> "-"
  v -> "#{v}"
end

delta = fn r, a, b -> if r[a] && r[b], do: r[b] - r[a] end

IO.puts(
  "| Run | Steps passed | Prompts | Done | Failed (expected) | Duplicated replies | Delivered replies |"
)

IO.puts("|---|---|---|---|---|---|---|")

for run <- runs do
  recs = run["records"]
  steps = run["steps"]
  passed = Enum.count(steps, & &1["ok"])
  skipped = Enum.count(steps, & &1["skipped"])
  done = Enum.count(recs, &(&1["status"] == "done"))
  failed = Enum.count(recs, &(&1["status"] in ["failed", "interrupted"]))
  reply_of = recs |> Enum.map(& &1["reply_of"]) |> Enum.reject(&is_nil/1)
  dups = length(reply_of) - length(Enum.uniq(reply_of))

  IO.puts(
    "| #{run["file"]} | #{passed}/#{length(steps) - skipped}#{if skipped > 0, do: " (#{skipped} skipped)"} | #{length(recs)} | #{done} | #{failed} | #{dups} | #{length(reply_of)} |"
  )
end

IO.puts("")
IO.puts("Latency in ms over completed turns, median / p90, by provider:")
IO.puts("")
IO.puts("| Run | Provider | n | Queue delay | First assistant text | Settled | Ready for next |")
IO.puts("|---|---|---|---|---|---|---|")

for run <- runs, provider <- ["claude", "codex"] do
  names = if provider == "claude", do: ["a", "b"], else: ["c"]
  recs = Enum.filter(run["records"], &(&1["to"] in names and &1["status"] == "done"))

  col = fn a, b ->
    xs = recs |> Enum.map(&delta.(&1, a, b)) |> Enum.reject(&is_nil/1)
    "#{ms.(pct.(xs, 0.5))} / #{ms.(pct.(xs, 0.9))}"
  end

  IO.puts(
    "| #{run["file"]} | #{provider} | #{length(recs)} | #{col.("queued_at", "started_at")} | #{col.("started_at", "first_output_at")} | #{col.("started_at", "ended_at")} | #{col.("started_at", "ready_at")} |"
  )
end

IO.puts("")
IO.puts("Tokens per completed turn from the transcript, median:")
IO.puts("")
IO.puts("| Run | Provider | Input (uncached) | Cache read | Cache write | Output |")
IO.puts("|---|---|---|---|---|---|")

for run <- runs, provider <- ["claude", "codex"] do
  names = if provider == "claude", do: ["a", "b"], else: ["c"]

  recs =
    Enum.filter(
      run["records"],
      &(&1["to"] in names and &1["status"] == "done" and is_map(&1["usage"]))
    )

  med = fn k -> recs |> Enum.map(& &1["usage"][k]) |> pct.(0.5) |> ms.() end

  IO.puts(
    "| #{run["file"]} | #{provider} | #{med.("input")} | #{med.("cache_read")} | #{med.("cache_write")} | #{med.("output")} |"
  )
end

IO.puts("")
IO.puts("Step details:")
IO.puts("")

for run <- runs, s <- run["steps"] do
  IO.puts(
    "- #{run["file"]} step #{s["step"]}: #{cond do
      s["skipped"] -> "skip"
      s["ok"] -> "pass"
      true -> "FAIL"
    end} #{String.slice(s["detail"], 0, 300)}"
  )
end
