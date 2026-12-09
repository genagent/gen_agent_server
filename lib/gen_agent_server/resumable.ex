defmodule GenAgentServer.Resumable do
  @moduledoc """
  GenAgent only calls a backend's `start_session/1`, never the optional
  `resume_session/2`. This builds, per backend, a delegating backend module
  that exports exactly the callbacks the real one does, and whose
  `start_session/1` calls `resume_session/2` when the options carry
  `:__resume__`. Sessions pass through untouched, so every other callback is
  a plain delegate. Works for any backend that implements `resume_session/2`.
  """

  @optional [
    prompt: 3,
    checkpoint_session: 2,
    update_session: 2,
    reset_session: 1,
    resume_session: 2
  ]
  @required [prompt: 2, terminate_session: 1]

  @doc "The resumable wrapper module for `backend`, created on first use."
  @spec wrap(module()) :: module()
  def wrap(backend) do
    wrapper = Module.concat(__MODULE__, backend)

    unless Code.ensure_loaded?(wrapper) do
      :global.trans({{__MODULE__, wrapper}, self()}, fn ->
        unless Code.ensure_loaded?(wrapper), do: create(wrapper, backend)
      end)
    end

    wrapper
  end

  defp create(wrapper, backend) do
    Code.ensure_loaded!(backend)

    delegates =
      for {fun, arity} <- @required ++ @optional, function_exported?(backend, fun, arity) do
        args = Macro.generate_arguments(arity, __MODULE__)

        quote do
          def unquote(fun)(unquote_splicing(args)),
            do: unquote(backend).unquote(fun)(unquote_splicing(args))
        end
      end

    body =
      quote do
        @moduledoc false
        def start_session(opts) do
          case Keyword.pop(opts, :__resume__) do
            {sid, opts} when is_binary(sid) ->
              if function_exported?(unquote(backend), :resume_session, 2),
                do: unquote(backend).resume_session(sid, opts),
                else: unquote(backend).start_session(opts)

            {_, opts} ->
              unquote(backend).start_session(opts)
          end
        end

        unquote_splicing(delegates)
      end

    {:module, ^wrapper, _, _} = Module.create(wrapper, body, Macro.Env.location(__ENV__))
    :ok
  end
end
