defmodule Mix.Tasks.RingLogger.Install.Docs do
  @moduledoc false

  @spec short_doc() :: String.t()
  def short_doc() do
    "Installs RingLogger as a Logger backend in your project."
  end

  @spec example() :: String.t()
  def example() do
    "mix igniter.install ring_logger"
  end

  @spec long_doc() :: String.t()
  def long_doc() do
    """
    #{short_doc()}

    This sets a project up the same way as `mix nerves.new` does:

    * `:logger_backends` is added to the dependencies in `mix.exs`
    * `RingLogger` is added as a logger backend in `config/runtime.exs`
    * In projects with a `config :nerves, application_sort: [init: [...]]`
      list (Nerves 2), `:logger_backends` is put first in it so that the
      startup of everything else is logged
    * In Nerves projects with `nerves_ssh` or `nerves_pack`, Elixir's default
      console log handler is turned off for the device in `config/target.exs`
      so that log messages only go to `RingLogger` there

    Existing logger configuration is kept. Projects that already list
    `RingLogger` under `config :logger, backends: [...]` are left alone.

    ## Example

    ```bash
    #{example()}
    ```
    """
  end
end

if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.RingLogger.Install do
    @shortdoc "#{__MODULE__.Docs.short_doc()}"

    @moduledoc __MODULE__.Docs.long_doc()

    use Igniter.Mix.Task

    alias Igniter.Code.Common
    alias Igniter.Code.Function
    alias Igniter.Project.Config
    alias Igniter.Project.Deps
    alias Sourceror.Zipper

    @logger_backends_dep {:logger_backends, "~> 1.0"}
    @runtime_config "config/runtime.exs"
    @add_backend_code """
    Application.ensure_all_started(:logger_backends)
    LoggerBackends.add(RingLogger)
    """
    @legacy_config_files ~w(config/config.exs config/target.exs config/host.exs config/runtime.exs)

    @impl Igniter.Mix.Task
    def info(_argv, _composing_task) do
      %Igniter.Mix.Task.Info{group: :ring_logger, example: __MODULE__.Docs.example()}
    end

    @impl Igniter.Mix.Task
    def igniter(igniter) do
      case Enum.filter(@legacy_config_files, &legacy_backend?(igniter, &1)) do
        [] ->
          igniter
          |> add_logger_backends_dep()
          |> add_backend_to_runtime_config()
          |> start_logger_backends_first()
          |> disable_default_handler()

        files ->
          Igniter.add_notice(igniter, """
          ring_logger: RingLogger is already listed under `config :logger, backends: [...]`
          in #{Enum.join(files, ", ")}, so it was not added again.

          Elixir has deprecated the `:backends` key. To get rid of the warning
          at startup, remove RingLogger from that list and rerun this installer.
          """)
      end
    end

    defp add_logger_backends_dep(igniter) do
      Deps.add_dep(igniter, @logger_backends_dep, on_exists: :skip)
    end

    defp add_backend_to_runtime_config(igniter) do
      Igniter.create_or_update_elixir_file(
        igniter,
        @runtime_config,
        "import Config\n\n" <> @add_backend_code,
        &add_backend/1
      )
    end

    defp add_backend(zipper) do
      root = Zipper.topmost_root(zipper)

      if any_node?(root, &add_ring_logger_call?/1) do
        {:ok, zipper}
      else
        {:ok, do_add_backend(Common.maybe_move_to_block(zipper))}
      end
    end

    # `LoggerBackends.add/1` needs the `:logger_backends` application, so it
    # goes below a top-level call that starts it when there is one. Otherwise
    # both lines go right below `import Config` so that the backend is added
    # no matter what the rest of the file does.
    defp do_add_backend(zipper) do
      both = @add_backend_code
      add = "LoggerBackends.add(RingLogger)"

      with :error <- move_to_ensure_started(zipper),
           :error <- Function.move_to_function_call_in_current_scope(zipper, :import, 1) do
        Common.add_code(zipper, both, placement: :before)
      else
        {:ok, %{node: node} = found} ->
          code = if ensure_started_call?(node), do: add, else: both
          Common.add_code(found, code, placement: :after)
      end
    end

    defp move_to_ensure_started(zipper) do
      Common.move_right(zipper, &ensure_started_call?(&1.node))
    end

    defp ensure_started_call?(
           {{:., _, [{:__aliases__, _, [:Application]}, :ensure_all_started]}, _, [arg | _]}
         ) do
      unwrap(arg) == :logger_backends
    end

    defp ensure_started_call?(_node), do: false

    defp add_ring_logger_call?({{:., _, [{:__aliases__, _, [:LoggerBackends]}, :add]}, _, args}) do
      mentions_ring_logger?(args)
    end

    defp add_ring_logger_call?(_node), do: false

    # Nerves 2 sorts the applications in the release. The list belongs to
    # `:nerves`, so it's only updated when the project already has one.
    defp start_logger_backends_first(igniter) do
      path = [:application_sort, :init]

      file =
        Enum.find(["target.exs", "config.exs"], fn file ->
          Igniter.exists?(igniter, Path.join("config", file)) and
            Config.configures_key?(igniter, file, :nerves, path)
        end)

      if file do
        Config.configure(igniter, file, :nerves, path, [:logger_backends],
          updater: &{:ok, prepend_logger_backends(&1)}
        )
      else
        igniter
      end
    end

    defp prepend_logger_backends(zipper) do
      with true <- Igniter.Code.List.list?(zipper),
           {:ok, zipper} <- Igniter.Code.List.prepend_new_to_list(zipper, :logger_backends) do
        zipper
      else
        _ -> zipper
      end
    end

    # Like `mix nerves.new`, the console logger is only turned off on devices
    # that can be reached over SSH. Doing it in config.exs would also silence
    # `mix test` and `iex -S mix` on the host.
    defp disable_default_handler(igniter) do
      ssh? = Enum.any?([:nerves_pack, :nerves_ssh], &Deps.has_dep?(igniter, &1))

      configured? =
        Igniter.exists?(igniter, "config/config.exs") and
          Config.configures_key?(igniter, "config.exs", :logger, [:default_handler])

      if ssh? and not configured? and Igniter.exists?(igniter, "config/target.exs") do
        Config.configure_new(igniter, "target.exs", :logger, [:default_handler], false)
      else
        igniter
      end
    end

    # True if RingLogger is in `config :logger, backends: [...]` or
    # `config :logger, :backends, [...]` in the given config file.
    defp legacy_backend?(igniter, path) do
      with true <- Igniter.exists?(igniter, path),
           {:ok, quoted} <- igniter |> read_content(path) |> Sourceror.parse_string() do
        any_node?(quoted, &legacy_backend_config?/1)
      else
        _ -> false
      end
    end

    defp legacy_backend_config?({:config, _, [app, key, value]}) do
      unwrap(app) == :logger and unwrap(key) == :backends and mentions_ring_logger?(value)
    end

    defp legacy_backend_config?({:config, _, [app, opts]}) when is_list(opts) do
      unwrap(app) == :logger and
        Enum.any?(opts, fn
          {key, value} -> unwrap(key) == :backends and mentions_ring_logger?(value)
          _ -> false
        end)
    end

    defp legacy_backend_config?(_node), do: false

    defp read_content(igniter, path) do
      igniter
      |> Igniter.include_existing_file(path)
      |> Map.fetch!(:rewrite)
      |> Rewrite.source!(path)
      |> Rewrite.Source.get(:content)
    end

    defp mentions_ring_logger?(quoted) do
      any_node?(quoted, &match?({:__aliases__, _, [:RingLogger]}, &1))
    end

    defp any_node?(quoted, fun) do
      {_quoted, found?} = Macro.prewalk(quoted, false, &{&1, &2 or fun.(&1)})
      found?
    end

    # Sourceror wraps literals in `:__block__` nodes to hold their metadata
    defp unwrap({:__block__, _, [value]}), do: value
    defp unwrap(value), do: value
  end
else
  defmodule Mix.Tasks.RingLogger.Install do
    @shortdoc "#{__MODULE__.Docs.short_doc()} | Install `igniter` to use"

    @moduledoc __MODULE__.Docs.long_doc()

    use Mix.Task

    @impl Mix.Task
    def run(_argv) do
      Mix.shell().error("""
      The task 'ring_logger.install' requires igniter. Please install igniter and try again.

      For more information, see: https://hexdocs.pm/igniter/readme.html#installation
      """)

      exit({:shutdown, 1})
    end
  end
end
