This is a web application written using the Phoenix web framework with Ash Framework for domain modeling.

## Project guidelines

- **API-first for every operator feature**: Never ship an operator capability as a LiveView-only `handle_event` flow. Put domain logic, RBAC, validation, and auditing in a shared module and expose an authenticated, RBAC-protected JSON API route alongside the UI (and project any new user-facing fields in SRQL + register mobile/CLI routes in `ServiceRadarWebNGWeb.Auth.NarrowScopes` in the same PR).
- Use `mix precommit` alias when you are done with all changes and fix any pending issues
- Use the already included and available `:req` (`Req`) library for HTTP requests, **avoid** `:httpoison`, `:tesla`, and `:httpc`. Req is included by default and is the preferred HTTP client for Phoenix apps
- Always set an explicit `retry` policy on outbound `Req` calls. The defaults (`retry: :safe_transient`, `max_retries: 3`, `retry_log_level: :warning`) turn one timeout into ~4 attempts with backoff and log a crash-like `** (Req.TransportError) ...` warning per attempt (see `Palisade.OutboundFetch.req_opts/0` for the shared auth policy)

## Ash Framework guidelines

ServiceRadar uses the [Ash Framework](https://ash-hq.org/) for domain-driven design. Ash resources are defined in `serviceradar_core` library.

### Resource patterns

- **Always** use `Ash.Changeset.for_create/for_update` with scope (or actor):
  ```elixir
  ServiceRadar.Inventory.Device
  |> Ash.Changeset.for_create(:create, attrs)
  |> Ash.create(scope: scope)
  ```

- **Always** use `Ash.Query.for_read` for queries:
  ```elixir
  ServiceRadar.Inventory.Device
  |> Ash.Query.for_read(:list, %{}, actor: actor)
  |> Ash.read()
  ```

- **Never** access `changeset.data` fields that don't exist - use `changeset.data.field_name` pattern
- `Ash.Changeset.get_data/2` **does** exist in Ash 3.x (`Ash.Changeset.get_data(changeset, :field)`), and is used throughout `serviceradar_core`. There is no `get_data/1`. Reading `changeset.data.field` directly is equivalent and usually clearer.
- **Do not depend on original data inside a change that runs atomically.** Under an atomic update there is no original row to read: `changeset.data` is an `%Ash.Changeset.OriginalDataNotAvailable{}` struct, and `get_data/2` raises `ArgumentError` rather than returning `nil`. This applies to bulk and query-based atomic updates; a record-based `Ash.update/2` still carries its data.
  - A guard that inspects prior state is therefore unreliable in exactly the case Ash prefers. Enforce those invariants where the database can see them instead:
    - **value invariants** → a `check_constraint` in the resource's `postgres` block
    - **row-level invariants** → a policy `forbid_if expr(...)`, which is evaluated as a filter
    - **post-commit side effects** → an `Ash.Notifier`, not `change after_action(...)`, which has no `atomic/3` and forces the whole action non-atomic
  - See `ServiceRadar.CompositeChecks.CompositeCheckRule` for all three in one resource.

- **A validation whose `atomic/3` returns a bare `:ok` is silently skipped when the action runs atomically.** Ash reads that as "this validation has nothing to check atomically", so it runs on create and quietly does not run on update — the validation appears to work and does not.
  Delegate instead, as `ServiceRadar.Notifications.Validations.ChannelFallbackChain` does:

  ```elixir
  @impl true
  def atomic(changeset, opts, context) do
    case validate(changeset, opts, context) do
      :ok -> :ok
      {:error, error} -> {:error, error}
    end
  end
  ```

  Note that a validation reading the *incoming* value has the mirror-image problem to a change reading the original: atomic changes live in `changeset.atomics`, not `changeset.attributes`, so `Ash.Changeset.get_attribute/2` returns `nil` and the validation rejects perfectly valid input. If a validation needs the new value, make it a `check_constraint`.

- **Never reach for `require_atomic? false` to make any of the above go away.** It silences the warning and gives up the atomicity guarantee. If an action genuinely cannot be atomic, implement `atomic/3`; if a guard cannot be expressed atomically, move it to the database as above.

### Dedicated Deployment Isolation

ServiceRadar uses a dedicated-deployment model:
- Each deployment is isolated (web-ng, core-elx, agent-gateway)
- CNPG credentials set PostgreSQL's `search_path` for schema isolation at infrastructure level
- No deployment identifier fields in application code - isolation is handled by the database connection

#### Passing scope via Ash.Scope

**Always** use the `scope:` option instead of threading separate `actor:` options. The `Ash.Scope.ToOpts` protocol extracts actor automatically:

```elixir
# In LiveViews - get scope from socket assigns
scope = socket.assigns.current_scope

# Pass scope to Ash operations
Ash.read(query, scope: scope)
Ash.create(changeset, scope: scope)

# Pass scope through SRQL
srql_module.query(query, %{scope: scope})
```

**Never** thread actor as a separate parameter:
```elixir
# DON'T DO THIS - deprecated pattern
Ash.read(query, actor: actor)
my_helper(socket, actor)

# DO THIS INSTEAD
Ash.read(query, scope: scope)
my_helper(socket, scope)
```

The scope struct (`ServiceRadarWebNG.Accounts.Scope`) contains:
- `user` - the current user (actor)
- Schema context is implicit from the database connection's search_path (dedicated deployment)

### Domains

| Domain | Location | Resources |
|--------|----------|-----------|
| `ServiceRadar.Identity` | `serviceradar_core` | User, ApiToken |
| `ServiceRadar.Inventory` | `serviceradar_core` | Device, DeviceGroup, Interface |
| `ServiceRadar.Infrastructure` | `serviceradar_core` | Partition, Gateway, Agent, Checker |
| `ServiceRadar.Monitoring` | `serviceradar_core` | PollingSchedule, ServiceCheck, Alert, Event |
| `ServiceRadar.Edge` | `serviceradar_core` | OnboardingPackage, OnboardingEvent |

### Pagination handling

Paginated read actions return `Ash.Page.Keyset` structs:
```elixir
{:ok, page} = Ash.read(query)
results = if is_struct(page, Ash.Page.Keyset), do: page.results, else: page
```

### Testing with Ash

Use test helpers from `ServiceRadarWebNG.AshTestHelpers`:
```elixir
use ServiceRadarWebNG.AshTestHelpers

test "creates device" do
  device = device_fixture()
  assert device.id
end
```

Available fixtures: `user_fixture/1`, `device_fixture/1`, `gateway_fixture/1`, `agent_fixture/2`, `alert_fixture/1`, etc.

Available actors: `system_actor/0`, `admin_actor/0`, `operator_actor/0`, `viewer_actor/0`

### Phoenix v1.8 guidelines

- **Always** begin your LiveView templates with `<Layouts.app flash={@flash} ...>` which wraps all inner content
- The `MyAppWeb.Layouts` module is aliased in the `my_app_web.ex` file, so you can use it without needing to alias it again
- For missing `current_scope` in a LiveView or layout, check the Authenticated Routes
  guidelines and the assigns passed to `<Layouts.app>`. For function components, see
  the explicit timezone attribute boundary in
  `lib/serviceradar_web_ng_web/live/settings/ansible_live.ex`.
- Phoenix v1.8 moved the `<.flash_group>` component to the `Layouts` module. You are **forbidden** from calling `<.flash_group>` outside of the `layouts.ex` module
- Out of the box, `core_components.ex` imports an `<.icon name="hero-x-mark" class="w-5 h-5"/>` component for for hero icons. **Always** use the `<.icon>` component for icons, **never** use `Heroicons` modules or similar
- **Always** use the imported `<.input>` component for form inputs from `core_components.ex` when available. `<.input>` is imported and using it will save steps and prevent errors
- If you override the default input classes (`<.input class="myclass px-2 py-1 rounded-lg">)`) class with your own values, no default classes are inherited, so your
custom classes must fully style the input

### JS and CSS guidelines

- **Use Tailwind CSS classes and custom CSS rules** to create polished, responsive, and visually stunning interfaces.
- Tailwindcss v4 **no longer needs a tailwind.config.js** and uses a new import syntax in `app.css`:

      @import "tailwindcss" source(none);
      @source "../css";
      @source "../js";
      @source "../../lib/my_app_web";

- **Always use and maintain this import syntax** in the app.css file for projects generated with `phx.new`
- **Never** use `@apply` when writing raw css
- **Prefer shared ServiceRadar design tokens and app primitives** over daisyUI.
  - Tokens: `sr-*` CSS variables / Tailwind utilities (`bg-sr-surface`, `text-sr-ink`, `rounded-sr-control`, `shadow-sr-button`, …) in `assets/css/app.css` — aligned with marketing and control.
  - Primitives: `UIComponents` (`ui_button`, `ui_input`, `ui_badge`, `ui_panel`, `ui_dropdown`, `ui_pagination`) and token-styled `<.input>` / `<.button>` in `core_components.ex`.
  - Shell chrome: ops topbar / public topbar in `layouts.ex` must not introduce new daisyUI `btn`/`menu`/`dropdown` classes.
  - OpenSpec: `openspec/changes/align-web-ng-with-marketing-design-system` tracks the phased daisyUI retirement. Existing page-level daisy classes may remain until their phase migrates them; do not add new daisy shell chrome.
  - daisyUI's plugin is disabled in `assets/css/app.css`; residual classes receive
    only the custom styles defined there. React components cannot use HEEx
    primitives, so use the shared tokens and Tailwind utilities described above.
  - Custom Tailwind is fine for layout and bespoke visuals when primitives do not cover the case.
- Out of the box **only the app.js and app.css bundles are supported**
  - You cannot reference an external vendor'd script `src` or link `href` in the layouts
  - You must import the vendor deps into app.js and app.css to use them
  - A hook that needs a large library is registered with `lazyHook` in `assets/js/hooks/index.js`, with every
    event it passes to `handleEvent` named in `events`. `//elixir/web-ng/assets:app_js_budget_test` fails when the
    script every page loads grows past its budget
  - **Never write inline <script>custom js</script> tags within templates**

### UI/UX & design guidelines

- **Produce world-class UI designs** with a focus on usability, aesthetics, and modern design principles
- Implement **subtle micro-interactions** (e.g., button hover effects, and smooth transitions)
- Ensure **clean typography, spacing, and layout balance** for a refined, premium look
- Focus on **delightful details** like hover effects, loading states, and smooth page transitions


<!-- phoenix-gen-auth-start -->
## SRQL catalog guidelines

`lib/serviceradar_web_ng_web/srql/catalog.ex` is not documentation. The visual
query builder reads it and emits SRQL tokens from it, so a wrong entry produces
a wrong query rather than a wrong help string. Two failure modes, both silent:

- **`Catalog.entity/1` never fails on an unknown id.** It falls through to a
  synthesized entry with `default_sort_field: "timestamp"` and
  `filter_fields: []`. An entity alias that the SRQL parser accepts and
  `EntityAccess` gates but `@entity_aliases` does not map therefore reaches the
  builder as a plausible-looking entity, and the builder emits
  `sort:timestamp:desc` against a table with no `timestamp` column. Every alias
  in `rust/srql/src/parser/entity.rs` needs a matching `@entity_aliases` entry;
  nothing enforces this, so assert it in a test.
- **`default_sort_field` overrides the Rust query's default, it does not
  describe it.** `Builder.maybe_add_sort/3` emits a `sort:` token for whatever
  the catalog names, and an explicit `sort:` replaces a per-entity compound
  default entirely. When the Rust side has a compound default that is
  load-bearing -- `device_sweep_overlap` lifting `declared_not_observed` rows
  ahead of rows that would otherwise bury them past `max_cursor_offset`,
  `endpoint_vulnerability_assessments` putting actionable rows first -- leave
  `default_sort_field` blank and say why in a comment.

## Authentication

- **Always** handle authentication flow at the router level with proper redirects
- **Always** be mindful of where to place routes. `phx.gen.auth` creates multiple router plugs and `live_session` scopes:
  - A plug `:fetch_current_scope_for_user` that is included in the default browser pipeline
  - A plug `:require_authenticated_user` that redirects to the log in page when the user is not authenticated
  - A `live_session :current_user` scope - for routes that need the current user but don't require authentication, similar to `:fetch_current_scope_for_user`
  - A `live_session :require_authenticated_user` scope - for routes that require authentication, similar to the plug with the same name
  - In both cases, a `@current_scope` is assigned to the Plug connection and LiveView socket
  - A plug `redirect_if_user_is_authenticated` that redirects to a default path in case the user is authenticated - useful for a registration page that should only be shown to unauthenticated users
- **Always let the user know in which router scopes, `live_session`, and pipeline you are placing the route, AND SAY WHY**
- `phx.gen.auth` assigns the `current_scope` assign - it **does not assign a `current_user` assign**
- Always pass the assign `current_scope` to context modules as first argument. When performing queries, use `current_scope.user` to filter the query results
- To derive/access `current_user` in templates, **always use the `@current_scope.user`**, never use **`@current_user`** in templates or LiveViews
- **Never** duplicate `live_session` names. A `live_session :current_user` can only be defined __once__ in the router, so all routes for the `live_session :current_user`  must be grouped in a single block
- Anytime you hit `current_scope` errors or the logged in session isn't displaying the right content, **always double check the router and ensure you are using the correct plug and `live_session` as described below**

### Routes that require authentication

LiveViews that require login should **always be placed inside the __existing__ `live_session :require_authenticated_user` block**:

    scope "/", AppWeb do
      pipe_through [:browser, :require_authenticated_user]

      live_session :require_authenticated_user,
        on_mount: [{ServiceRadarWebNGWeb.UserAuth, :require_authenticated}] do
        # phx.gen.auth generated routes
        live "/users/settings", UserLive.Settings, :edit
        live "/users/settings/confirm-email/:token", UserLive.Settings, :confirm_email
        # our own routes that require logged in user
        live "/", MyLiveThatRequiresAuth, :index
      end
    end

Controller routes must be placed in a scope that sets the `:require_authenticated_user` plug:

    scope "/", AppWeb do
      pipe_through [:browser, :require_authenticated_user]

      get "/", MyControllerThatRequiresAuth, :index
    end

### Routes that work with or without authentication

LiveViews that can work with or without authentication, **always use the __existing__ `:current_user` scope**, ie:

    scope "/", MyAppWeb do
      pipe_through [:browser]

      live_session :current_user,
        on_mount: [{ServiceRadarWebNGWeb.UserAuth, :mount_current_scope}] do
        # our own routes that work with or without authentication
        live "/", PublicLive
      end
    end

Controllers automatically have the `current_scope` available if they use the `:browser` pipeline.

<!-- phoenix-gen-auth-end -->

<!-- usage-rules-start -->

<!-- phoenix:elixir-start -->
## Elixir guidelines

- Elixir lists **do not support index based access via the access syntax**

  **Never do this (invalid)**:

      i = 0
      mylist = ["blue", "green"]
      mylist[i]

  Instead, **always** use `Enum.at`, pattern matching, or `List` for index based list access, ie:

      i = 0
      mylist = ["blue", "green"]
      Enum.at(mylist, i)

- Elixir variables are immutable, but can be rebound, so for block expressions like `if`, `case`, `cond`, etc
  you *must* bind the result of the expression to a variable if you want to use it and you CANNOT rebind the result inside the expression, ie:

      # INVALID: we are rebinding inside the `if` and the result never gets assigned
      if connected?(socket) do
        socket = assign(socket, :val, val)
      end

      # VALID: we rebind the result of the `if` to a new variable
      socket =
        if connected?(socket) do
          assign(socket, :val, val)
        end

- **Never** nest multiple modules in the same file as it can cause cyclic dependencies and compilation errors
- **Never** use map access syntax (`changeset[:field]`) on structs as they do not implement the Access behaviour by default. For regular structs, you **must** access the fields directly, such as `my_struct.field` or use higher level APIs that are available on the struct if they exist, `Ecto.Changeset.get_field/2` for changesets
- Elixir's standard library has everything necessary for date and time manipulation. Familiarize yourself with the common `Time`, `Date`, `DateTime`, and `Calendar` interfaces by accessing their documentation as necessary. **Never** install additional dependencies unless asked or for date/time parsing (which you can use the `date_time_parser` package)
- Don't use `String.to_atom/1` on user input (memory leak risk)
- Predicate function names should not start with `is_` and should end in a question mark. Names like `is_thing` should be reserved for guards
- Elixir's builtin OTP primitives like `DynamicSupervisor` and `Registry`, require names in the child spec, such as `{DynamicSupervisor, name: MyApp.MyDynamicSup}`, then you can use `DynamicSupervisor.start_child(MyApp.MyDynamicSup, child_spec)`
- Use `Task.async_stream(collection, callback, options)` for concurrent enumeration with back-pressure. The majority of times you will want to pass `timeout: :infinity` as option

## Mix guidelines

- Read the docs and options before using tasks (by using `mix help task_name`)
- To debug test failures, run tests in a specific file with `mix test test/my_test.exs` or run all previously failed tests with `mix test --failed`
- `mix deps.clean --all` is **almost never needed**. **Avoid** using it unless you have good reason

## Test guidelines

- **Always use `start_supervised!/1`** to start processes in tests as it guarantees cleanup between tests
- **Avoid** `Process.sleep/1` and `Process.alive?/1` in tests
  - Instead of sleeping to wait for a process to finish, **always** use `Process.monitor/1` and assert on the DOWN message:

      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, :normal}

   - Instead of sleeping to synchronize before the next call, **always** use `_ = :sys.get_state/1` to ensure the process has handled prior messages
<!-- phoenix:elixir-end -->

<!-- phoenix:phoenix-start -->
## Phoenix guidelines

- Remember Phoenix router `scope` blocks include an optional alias which is prefixed for all routes within the scope. **Always** be mindful of this when creating routes within a scope to avoid duplicate module prefixes.

- You **never** need to create your own `alias` for route definitions! The `scope` provides the alias, ie:

      scope "/admin", AppWeb.Admin do
        pipe_through :browser

        live "/users", UserLive, :index
      end

  the UserLive route would point to the `AppWeb.Admin.UserLive` module

- `Phoenix.View` no longer is needed or included with Phoenix, don't use it
<!-- phoenix:phoenix-end -->

<!-- phoenix:ecto-start -->
## Ecto Guidelines

- **Always** preload Ecto associations in queries when they'll be accessed in templates, ie a message that needs to reference the `message.user.email`
- Remember `import Ecto.Query` and other supporting modules when you write `seeds.exs`
- `Ecto.Schema` fields always use the `:string` type, even for `:text`, columns, ie: `field :name, :string`
- `Ecto.Changeset.validate_number/2` **DOES NOT SUPPORT the `:allow_nil` option**. By default, Ecto validations only run if a change for the given field exists and the change value is not nil, so such as option is never needed
- You **must** use `Ecto.Changeset.get_field(changeset, :field)` to access changeset fields
- Fields which are set programatically, such as `user_id`, must not be listed in `cast` calls or similar for security purposes. Instead they must be explicitly set when creating the struct
- **Always** invoke `mix ecto.gen.migration migration_name_using_underscores` when generating migration files, so the correct timestamp and conventions are applied

## Running Tests with Docker Compose Database

When running tests against the local Docker Compose PostgreSQL database, you need TLS certificates and proper credentials.

### 1. Extract TLS Certificates from Docker Volume

```bash
# Create directory for certs
mkdir -p /tmp/sr-certs

# Copy certs from docker volume
docker run --rm -v serviceradar_cert-data:/certs -v /tmp/sr-certs:/out alpine \
  sh -c "cp /certs/root.pem /certs/db-client.pem /certs/db-client-key.pem /out/ && chmod 644 /out/*.pem"

# Fix key permissions
sudo chmod 600 /tmp/sr-certs/db-client-key.pem
sudo chown $USER /tmp/sr-certs/db-client-key.pem
```

### 2. Find Database Credentials

Get the database credentials from the running container:

```bash
APP_PASSWORD=$(docker compose exec -T cnpg cat /etc/serviceradar/cnpg/serviceradar-password)
```

### 3. Run Tests with Full Configuration

```bash
env SERVICERADAR_REQUIRE_DB_TESTS=1 \
  TEST_CNPG_PORT=5455 \
  TEST_CNPG_DATABASE=serviceradar \
  TEST_CNPG_USERNAME=serviceradar \
  TEST_CNPG_PASSWORD="${APP_PASSWORD}" \
  CNPG_SSL_MODE=verify-ca \
  CNPG_CA_FILE=/tmp/sr-certs/root.pem \
  CNPG_CERT_FILE=/tmp/sr-certs/db-client.pem \
  CNPG_KEY_FILE=/tmp/sr-certs/db-client-key.pem \
  mix test test/path/to/test.exs --trace
```

### Environment Variables Reference

| Variable | Default | Description |
|----------|---------|-------------|
| `SERVICERADAR_REQUIRE_DB_TESTS` | (unset) | Set to `1` to enable database tests |
| `TEST_CNPG_PORT` | `5432` | PostgreSQL port (Docker uses `5455`) |
| `TEST_CNPG_DATABASE` | `serviceradar` | Database name |
| `TEST_CNPG_USERNAME` | `postgres` | Database username |
| `TEST_CNPG_PASSWORD` | (unset) | Database password (read from `cnpg-credentials` volume in Docker Compose) |
| `CNPG_SSL_MODE` | `disable` | Set to `verify-ca` for TLS |
| `CNPG_CA_FILE` | (unset) | Path to CA certificate |
| `CNPG_CERT_FILE` | (unset) | Path to client certificate |
| `CNPG_KEY_FILE` | (unset) | Path to client key |

### Quick Reference

```bash
# One-liner to extract certs and run a specific test file
mkdir -p /tmp/sr-certs && \
docker run --rm -v serviceradar_cert-data:/certs -v /tmp/sr-certs:/out alpine \
  sh -c "cp /certs/root.pem /certs/db-client.pem /certs/db-client-key.pem /out/ && chmod 644 /out/*.pem" && \
sudo chown $USER /tmp/sr-certs/*.pem && \
env SERVICERADAR_REQUIRE_DB_TESTS=1 TEST_CNPG_PORT=5455 TEST_CNPG_DATABASE=serviceradar \
  TEST_CNPG_USERNAME=serviceradar TEST_CNPG_PASSWORD=serviceradar \
  CNPG_SSL_MODE=verify-ca CNPG_CA_FILE=/tmp/sr-certs/root.pem \
  CNPG_CERT_FILE=/tmp/sr-certs/db-client.pem CNPG_KEY_FILE=/tmp/sr-certs/db-client-key.pem \
  mix test test/app_domain/srql_param_types_test.exs --trace
```
<!-- phoenix:ecto-end -->

<!-- phoenix:html-start -->
## Phoenix HTML guidelines

- Phoenix templates **always** use `~H` or .html.heex files (known as HEEx), **never** use `~E`
- **Always** use the imported `Phoenix.Component.form/1` and `Phoenix.Component.inputs_for/1` function to build forms. **Never** use `Phoenix.HTML.form_for` or `Phoenix.HTML.inputs_for` as they are outdated
- When building forms **always** use the already imported `Phoenix.Component.to_form/2` (`assign(socket, form: to_form(...))` and `<.form for={@form} id="msg-form">`), then access those forms in the template via `@form[:field]`
- **Always** add unique DOM IDs to key elements (like forms, buttons, etc) when writing templates, these IDs can later be used in tests (`<.form for={@form} id="product-form">`)
- For "app wide" template imports, you can import/alias into the `my_app_web.ex`'s `html_helpers` block, so they will be available to all LiveViews, LiveComponent's, and all modules that do `use MyAppWeb, :html` (replace "my_app" by the actual app name)

- Elixir supports `if/else` but **does NOT support `if/else if` or `if/elsif`**. **Never use `else if` or `elseif` in Elixir**, **always** use `cond` or `case` for multiple conditionals.

  **Never do this (invalid)**:

      <%= if condition do %>
        ...
      <% else if other_condition %>
        ...
      <% end %>

  Instead **always** do this:

      <%= cond do %>
        <% condition -> %>
          ...
        <% condition2 -> %>
          ...
        <% true -> %>
          ...
      <% end %>

- HEEx require special tag annotation if you want to insert literal curly's like `{` or `}`. If you want to show a textual code snippet on the page in a `<pre>` or `<code>` block you *must* annotate the parent tag with `phx-no-curly-interpolation`:

      <code phx-no-curly-interpolation>
        let obj = {key: "val"}
      </code>

  Within `phx-no-curly-interpolation` annotated tags, you can use `{` and `}` without escaping them, and dynamic Elixir expressions can still be used with `<%= ... %>` syntax

- HEEx class attrs support lists, but you must **always** use list `[...]` syntax. You can use the class list syntax to conditionally add classes, **always do this for multiple class values**:

      <a class={[
        "px-2 text-white",
        @some_flag && "py-5",
        if(@other_condition, do: "border-red-500", else: "border-blue-100"),
        ...
      ]}>Text</a>

  and **always** wrap `if`'s inside `{...}` expressions with parens, like done above (`if(@other_condition, do: "...", else: "...")`)

  and **never** do this, since it's invalid (note the missing `[` and `]`):

      <a class={
        "px-2 text-white",
        @some_flag && "py-5"
      }> ...
      => Raises compile syntax error on invalid HEEx attr syntax

- **Never** use `<% Enum.each %>` or non-for comprehensions for generating template content, instead **always** use `<%= for item <- @collection do %>`
- HEEx HTML comments use `<%!-- comment --%>`. **Always** use the HEEx HTML comment syntax for template comments (`<%!-- comment --%>`)
- HEEx allows interpolation via `{...}` and `<%= ... %>`, but the `<%= %>` **only** works within tag bodies. **Always** use the `{...}` syntax for interpolation within tag attributes, and for interpolation of values within tag bodies. **Always** interpolate block constructs (if, cond, case, for) within tag bodies using `<%= ... %>`.

  **Always** do this:

      <div id={@id}>
        {@my_assign}
        <%= if @some_block_condition do %>
          {@another_assign}
        <% end %>
      </div>

  and **Never** do this – the program will terminate with a syntax error:

      <%!-- THIS IS INVALID NEVER EVER DO THIS --%>
      <div id="<%= @invalid_interpolation %>">
        {if @invalid_block_construct do}
        {end}
      </div>
<!-- phoenix:html-end -->

<!-- phoenix:liveview-start -->
## Phoenix LiveView guidelines

- **Never** use the deprecated `live_redirect` and `live_patch` functions, instead **always** use the `<.link navigate={href}>` and  `<.link patch={href}>` in templates, and `push_navigate` and `push_patch` functions LiveViews
- **Avoid LiveComponent's** unless you have a strong, specific need for them
- LiveViews should be named like `AppWeb.WeatherLive`, with a `Live` suffix. When you go to add LiveView routes to the router, the default `:browser` scope is **already aliased** with the `AppWeb` module, so you can just do `live "/weather", WeatherLive`

### LiveView streams

- **Always** use LiveView streams for collections for assigning regular lists to avoid memory ballooning and runtime termination with the following operations:
  - basic append of N items - `stream(socket, :messages, [new_msg])`
  - resetting stream with new items - `stream(socket, :messages, [new_msg], reset: true)` (e.g. for filtering items)
  - prepend to stream - `stream(socket, :messages, [new_msg], at: -1)`
  - deleting items - `stream_delete(socket, :messages, msg)`

- When using the `stream/3` interfaces in the LiveView, the LiveView template must 1) always set `phx-update="stream"` on the parent element, with a DOM id on the parent element like `id="messages"` and 2) consume the `@streams.stream_name` collection and use the id as the DOM id for each child. For a call like `stream(socket, :messages, [new_msg])` in the LiveView, the template would be:

      <div id="messages" phx-update="stream">
        <div :for={{id, msg} <- @streams.messages} id={id}>
          {msg.text}
        </div>
      </div>

- LiveView streams are *not* enumerable, so you cannot use `Enum.filter/2` or `Enum.reject/2` on them. Instead, if you want to filter, prune, or refresh a list of items on the UI, you **must refetch the data and re-stream the entire stream collection, passing reset: true**:

      def handle_event("filter", %{"filter" => filter}, socket) do
        # re-fetch the messages based on the filter
        messages = list_messages(filter)

        {:noreply,
         socket
         |> assign(:messages_empty?, messages == [])
         # reset the stream with the new messages
         |> stream(:messages, messages, reset: true)}
      end

- LiveView streams *do not support counting or empty states*. If you need to display a count, you must track it using a separate assign. For empty states, you can use Tailwind classes:

      <div id="tasks" phx-update="stream">
        <div class="hidden only:block">No tasks yet</div>
        <div :for={{id, task} <- @stream.tasks} id={id}>
          {task.name}
        </div>
      </div>

  The above only works if the empty state is the only HTML block alongside the stream for-comprehension.

- When updating an assign that should change content inside any streamed item(s), you MUST re-stream the items
  along with the updated assign:

      def handle_event("edit_message", %{"message_id" => message_id}, socket) do
        message = Chat.get_message!(message_id)
        edit_form = to_form(Chat.change_message(message, %{content: message.content}))

        # re-insert message so @editing_message_id toggle logic takes effect for that stream item
        {:noreply,
         socket
         |> stream_insert(:messages, message)
         |> assign(:editing_message_id, String.to_integer(message_id))
         |> assign(:edit_form, edit_form)}
      end

  And in the template:

      <div id="messages" phx-update="stream">
        <div :for={{id, message} <- @streams.messages} id={id} class="flex group">
          {message.username}
          <%= if @editing_message_id == message.id do %>
            <%!-- Edit mode --%>
            <.form for={@edit_form} id="edit-form-#{message.id}" phx-submit="save_edit">
              ...
            </.form>
          <% end %>
        </div>
      </div>

- **Never** use the deprecated `phx-update="append"` or `phx-update="prepend"` for collections

### LiveView JavaScript interop

- Remember anytime you use `phx-hook="MyHook"` and that JS hook manages its own DOM, you **must** also set the `phx-update="ignore"` attribute
- **Always** provide an unique DOM id alongside `phx-hook` otherwise a compiler error will be raised

LiveView hooks come in two flavors, 1) colocated js hooks for "inline" scripts defined inside HEEx,
and 2) external `phx-hook` annotations where JavaScript object literals are defined and passed to the `LiveSocket` constructor.

#### Inline colocated js hooks

**Never** write raw embedded `<script>` tags in heex as they are incompatible with LiveView.
Instead, **always use a colocated js hook script tag (`:type={Phoenix.LiveView.ColocatedHook}`)
when writing scripts inside the template**:

    <input type="text" name="user[phone_number]" id="user-phone-number" phx-hook=".PhoneNumber" />
    <script :type={Phoenix.LiveView.ColocatedHook} name=".PhoneNumber">
      export default {
        mounted() {
          this.el.addEventListener("input", e => {
            let match = this.el.value.replace(/\D/g, "").match(/^(\d{3})(\d{3})(\d{4})$/)
            if(match) {
              this.el.value = `${match[1]}-${match[2]}-${match[3]}`
            }
          })
        }
      }
    </script>

- colocated hooks are automatically integrated into the app.js bundle
- colocated hooks names **MUST ALWAYS** start with a `.` prefix, i.e. `.PhoneNumber`

#### External phx-hook

External JS hooks (`<div id="myhook" phx-hook="MyHook">`) must be placed in `assets/js/` and passed to the
LiveSocket constructor:

    const MyHook = {
      mounted() { ... }
    }
    let liveSocket = new LiveSocket("/live", Socket, {
      hooks: { MyHook }
    });

#### Pushing events between client and server

Use LiveView's `push_event/3` when you need to push events/data to the client for a phx-hook to handle.
**Always** return or rebind the socket on `push_event/3` when pushing events:

    # re-bind socket so we maintain event state to be pushed
    socket = push_event(socket, "my_event", %{...})

    # or return the modified socket directly:
    def handle_event("some_event", _, socket) do
      {:noreply, push_event(socket, "my_event", %{...})}
    end

Pushed events can then be picked up in a JS hook with `this.handleEvent`:

    mounted() {
      this.handleEvent("my_event", data => console.log("from server:", data));
    }

Clients can also push an event to the server and receive a reply with `this.pushEvent`:

    mounted() {
      this.el.addEventListener("click", e => {
        this.pushEvent("my_event", { one: 1 }, reply => console.log("got reply from server:", reply));
      })
    }

Where the server handled it via:

    def handle_event("my_event", %{"one" => 1}, socket) do
      {:reply, %{two: 2}, socket}
    end

### LiveView tests

- `Phoenix.LiveViewTest` module and `LazyHTML` (included) for making your assertions
- Form tests are driven by `Phoenix.LiveViewTest`'s `render_submit/2` and `render_change/2` functions
- Come up with a step-by-step test plan that splits major test cases into small, isolated files. You may start with simpler tests that verify content exists, gradually add interaction tests
- **Always reference the key element IDs you added in the LiveView templates in your tests** for `Phoenix.LiveViewTest` functions like `element/2`, `has_element/2`, selectors, etc
- **Never** tests again raw HTML, **always** use `element/2`, `has_element/2`, and similar: `assert has_element?(view, "#my-form")`
- Instead of relying on testing text content, which can change, favor testing for the presence of key elements
- Focus on testing outcomes rather than implementation details
- Be aware that `Phoenix.Component` functions like `<.form>` might produce different HTML than expected. Test against the output HTML structure, not your mental model of what you expect it to be
- When facing test failures with element selectors, add debug statements to print the actual HTML, but use `LazyHTML` selectors to limit the output, ie:

      html = render(view)
      document = LazyHTML.from_fragment(html)
      matches = LazyHTML.filter(document, "your-complex-selector")
      IO.inspect(matches, label: "Matches")

### Form handling

#### Creating a form from params

If you want to create a form based on `handle_event` params:

    def handle_event("submitted", params, socket) do
      {:noreply, assign(socket, form: to_form(params))}
    end

When you pass a map to `to_form/1`, it assumes said map contains the form params, which are expected to have string keys.

You can also specify a name to nest the params:

    def handle_event("submitted", %{"user" => user_params}, socket) do
      {:noreply, assign(socket, form: to_form(user_params, as: :user))}
    end

#### Creating a form from changesets

When using changesets, the underlying data, form params, and errors are retrieved from it. The `:as` option is automatically computed too. E.g. if you have a user schema:

    defmodule MyApp.Users.User do
      use Ecto.Schema
      ...
    end

And then you create a changeset that you pass to `to_form`:

    %MyApp.Users.User{}
    |> Ecto.Changeset.change()
    |> to_form()

Once the form is submitted, the params will be available under `%{"user" => user_params}`.

In the template, the form form assign can be passed to the `<.form>` function component:

    <.form for={@form} id="todo-form" phx-change="validate" phx-submit="save">
      <.input field={@form[:field]} type="text" />
    </.form>

Always give the form an explicit, unique DOM ID, like `id="todo-form"`.

#### Avoiding form errors

**Always** use a form assigned via `to_form/2` in the LiveView, and the `<.input>` component in the template. In the template **always access forms this**:

    <%!-- ALWAYS do this (valid) --%>
    <.form for={@form} id="my-form">
      <.input field={@form[:field]} type="text" />
    </.form>

And **never** do this:

    <%!-- NEVER do this (invalid) --%>
    <.form for={@changeset} id="my-form">
      <.input field={@changeset[:field]} type="text" />
    </.form>

- You are FORBIDDEN from accessing the changeset in the template as it will cause errors
- **Never** use `<.form let={f} ...>` in the template, instead **always use `<.form for={@form} ...>`**, then drive all form references from the form assign as in `@form[:field]`. The UI should **always** be driven by a `to_form/2` assigned in the LiveView module that is derived from a changeset
<!-- phoenix:liveview-end -->

<!-- usage-rules-end -->

## Tests here are excluded by default

`test/test_helper.exs` configures `exclude: [:test], include: [:db_free]` for
`//elixir/web-ng:unit_tests`. That tier is an allow-list: a file in the glob is
loaded, and only `@moduletag :db_free` (or `@tag :db_free` on one case) runs.
This is the opposite of `serviceradar_core`, whose unit tier is a deny-list and
therefore defaults to running.

Every test needs one lane tag. `ServiceRadarWebNG.Test.LaneCoverageGuard`
(registered only in that database-free configuration) fails the lane when an
excluded or skipped test has none of them.

| Tag | Lane | Also required |
| --- | --- | --- |
| `:db_free` | `//elixir/web-ng:unit_tests` | nothing else; the unit target globs `test/**/*_test.exs` except `test/integration` and `test/property` |
| `:web_ng_shared_fixture_db` | the `//elixir/web-ng:networks_live_db_test` shards (`networks_live_db_test_<n>`, one list each in `NETWORKS_LIVE_DB_SHARD_SRCS`) or the dedicated `//elixir/web-ng:plugin_config_cli_db_test` lane | add the file to exactly one shard's list, balancing measured runtime (for the networks lane, also to `SHARED_FIXTURE_SOURCES` in `build/contracts/web_ng_db_runner_contract_test.py`, which requires the shards to partition it; each shard checks only that it selects at least one test, so there is no count to update); routing is enforced by the evaluated `srcs` in `build/contracts/web_ng_test_lane_routing_contract_test.py` |
| `:topology_atlas_db` | the `//elixir/web-ng:topology_atlas_db_test` shards (`TOPOLOGY_ATLAS_DB_SHARD_SRCS`) | add the file to one shard's list |

Every shard owns its own disposable clone, named in `//build:web_ng_db_lanes.bzl`, and the
BazelCI Web-NG DB action runs all of them in one concurrent `bazel test`. A new shard needs a
new lane name there; never point two targets at the same lane.

`test/integration` and `test/property` are outside the unit glob. A file there
that no `//elixir/web-ng` `ex_unit_test` target's evaluated `srcs` loads must
be listed, with a reason, in `UNROUTED_TEST_SOURCES` in
`build/contracts/web_ng_test_lane_routing_contract_test.py`. A manual target a
workflow runs by name counts: its `srcs` entry is routing, not an exemption.

The `after_suite` hook in `test_helper.exs` fails a target that executes zero
tests. It does not see one untagged test inside a shard that still ran
something; the guard does.
