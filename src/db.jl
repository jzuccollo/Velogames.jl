"""
PostgreSQL storage backend for Velogames.jl (`VGLEAGUE_DB_URL`).

Implements typed `DataFrames` loaders and transactional upserts for all 27
archive data types, `fetch_runs` provenance/logging, reference tables (`races`,
`season_game_slugs`), and unified league tables (`leagues`, `league_catalogues`,
`league_rosters`, `league_winners`, `league_snapshots`).

Reads and writes PostgreSQL unconditionally in live usage. Unit tests that pass
an explicit scratch `VELOGAMES_ARCHIVE` directory (`mktempdir()`) route to that
directory so tests remain isolated from the database.
"""

const _DB_CONN = Ref{Union{LibPQ.Connection,Nothing}}(nothing)
const _DB_CONN_URL = Ref{String}("")

# ---------------------------------------------------------------------------
# Backend selection and connection management
# ---------------------------------------------------------------------------

function _load_dotenv!()
    candidates = unique([joinpath(pwd(), ".env"), joinpath(dirname(@__DIR__), ".env")])
    for path in candidates
        isfile(path) || continue
        for raw in eachline(path)
            line = strip(raw)
            (isempty(line) || startswith(line, "#") || !occursin('=', line)) && continue
            k, v = split(line, '='; limit = 2)
            key = strip(k)
            val = strip(strip(v), ['"', '\''])
            haskey(ENV, key) || (ENV[key] = val)
        end
    end
    return nothing
end

"""
    has_db_url() -> Bool

Whether `VGLEAGUE_DB_URL` is available in `ENV` or in a local `.env` file.
"""
function has_db_url()::Bool
    !isempty(strip(get(ENV, "VGLEAGUE_DB_URL", ""))) && return true
    _load_dotenv!()
    return !isempty(strip(get(ENV, "VGLEAGUE_DB_URL", "")))
end

"""
    db_url() -> String

Resolve `VGLEAGUE_DB_URL` from `ENV` or `.env`. Errors if unset.
"""
function db_url()::String
    url = strip(get(ENV, "VGLEAGUE_DB_URL", ""))
    if isempty(url)
        _load_dotenv!()
        url = strip(get(ENV, "VGLEAGUE_DB_URL", ""))
    end
    isempty(url) && error(
        "VGLEAGUE_DB_URL is not set. Add it to .env or export it before using the PostgreSQL backend.",
    )
    return String(url)
end

"""
    storage_backend() -> Symbol

Return the active storage backend: `:postgres` (unconditional in live usage),
or `:arrow` only when `VELOGAMES_ARCHIVE` is explicitly set in the environment
(e.g. unit tests targeting a scratch directory).
"""
storage_backend()::Symbol =
    isempty(strip(get(ENV, "VELOGAMES_ARCHIVE", ""))) ? :postgres : :arrow

"""Whether archive reads and writes should use PostgreSQL."""
use_postgres()::Bool = storage_backend() === :postgres

"""
Whether a call with `dir` should route to PostgreSQL.

Callers that explicitly pass a non-default `archive_dir` (such as unit tests
using `mktempdir()`) stay on the filesystem Arrow path even when PostgreSQL is
the active default backend.
"""
_use_postgres(dir::AbstractString)::Bool = use_postgres() && String(dir) == archive_dir()

"""
    with_db_url(f, url)

Run `f()` with `VGLEAGUE_DB_URL` set to `url` and PostgreSQL active.
Closes any cached connection before and after so the target database is isolated.
"""
function with_db_url(f::Function, url::AbstractString)
    close_db_connection!()
    try
        return withenv(
            "VGLEAGUE_DB_URL" => String(url),
            "VELOGAMES_ARCHIVE" => nothing,
        ) do
            f()
        end
    finally
        close_db_connection!()
    end
end

"""
    close_db_connection!() -> Nothing

Close the shared PostgreSQL connection if open.
"""
function close_db_connection!()
    conn = _DB_CONN[]
    if conn !== nothing
        try
            close(conn)
        catch
        end
        _DB_CONN[] = nothing
        _DB_CONN_URL[] = ""
    end
    return nothing
end

"""
    get_db_connection() -> LibPQ.Connection

Return a shared PostgreSQL connection for the current `db_url()`, reopening if
the URL changed or the connection closed.
"""
function get_db_connection()::LibPQ.Connection
    url = db_url()
    conn = _DB_CONN[]
    if conn !== nothing && _DB_CONN_URL[] == url
        if LibPQ.status(conn) == LibPQ.libpq_c.CONNECTION_OK
            return conn
        end
        close_db_connection!()
    elseif conn !== nothing
        close_db_connection!()
    end
    new_conn = LibPQ.Connection(url)
    _DB_CONN[] = new_conn
    _DB_CONN_URL[] = url
    return new_conn
end

"""
    db_transaction(f, conn=get_db_connection())

Execute `f(conn)` inside a `BEGIN` / `COMMIT` transaction, rolling back on error.
"""
function db_transaction(f::Function, conn::LibPQ.Connection = get_db_connection())
    LibPQ.execute(conn, "BEGIN")
    try
        out = f(conn)
        LibPQ.execute(conn, "COMMIT")
        return out
    catch
        try
            LibPQ.execute(conn, "ROLLBACK")
        catch
            close_db_connection!()
        end
        rethrow()
    end
end

# ---------------------------------------------------------------------------
# Typed column conversion helpers (SQL -> exact Julia types)
# ---------------------------------------------------------------------------

_col_str(v) = String[String(x) for x in v]
_col_int(v) = Int[Int(x) for x in v]
_col_float(v) = Float64[Float64(x) for x in v]
_col_bool(v) = Bool[Bool(x) for x in v]
_col_date_str(v) = String[ismissing(x) ? "" : string(x) for x in v]

function _col_opt_str(v; keep_union::Bool = false)
    if keep_union || any(ismissing, v)
        return Union{Missing,String}[ismissing(x) ? missing : String(x) for x in v]
    end
    return String[String(x) for x in v]
end

function _col_opt_int(v; keep_union::Bool = false)
    if keep_union || any(ismissing, v)
        return Union{Missing,Int}[ismissing(x) ? missing : Int(x) for x in v]
    end
    return Int[Int(x) for x in v]
end

function _col_opt_float(v; keep_union::Bool = false)
    if keep_union || any(ismissing, v)
        return Union{Missing,Float64}[ismissing(x) ? missing : Float64(x) for x in v]
    end
    return Float64[Float64(x) for x in v]
end

function _col_opt_bool(v; keep_union::Bool = false)
    if keep_union || any(ismissing, v)
        return Union{Missing,Bool}[ismissing(x) ? missing : Bool(x) for x in v]
    end
    return Bool[Bool(x) for x in v]
end

# Bind-safe scalars for LibPQ (missing -> SQL NULL, NaN/Inf -> missing)
function _sql_int(v)
    (v === nothing || ismissing(v)) && return missing
    if v isa AbstractFloat
        (isnan(v) || isinf(v)) && return missing
        return Int(round(v))
    end
    return Int(v)
end

function _sql_float(v)
    (v === nothing || ismissing(v)) && return missing
    f = Float64(v)
    (isnan(f) || isinf(f)) && return missing
    return f
end

function _sql_str(v, default::String = "")
    (v === nothing || ismissing(v)) && return default
    return String(v)
end

function _sql_opt_str(v)
    (v === nothing || ismissing(v)) && return missing
    s = String(v)
    return isempty(s) ? missing : s
end

function _sql_bool(v)
    (v === nothing || ismissing(v)) && return missing
    return Bool(v)
end

function _json_safe(v)
    (v === nothing || ismissing(v)) && return nothing
    v isa Bool && return v
    v isa Integer && return Int(v)
    if v isa AbstractFloat
        (isnan(v) || isinf(v)) && return nothing
        return Float64(v)
    end
    v isa AbstractString && return String(v)
    v isa Symbol && return String(v)
    if v isa AbstractVector || v isa Tuple
        return [_json_safe(x) for x in v]
    end
    if v isa AbstractDict
        return Dict(String(k) => _json_safe(val) for (k, val) in pairs(v))
    end
    return string(v)
end

function _split_league_key(key::AbstractString)
    idx = findlast('_', key)
    idx === nothing &&
        error("Invalid league key $(repr(key)): expected {game_slug}_{league_id}")
    return String(key[1:prevind(key, idx)]), String(key[nextind(key, idx):end])
end

function _format_pg_timestamp(ts)::String
    (ts === nothing || ismissing(ts)) && return ""
    s = string(ts)
    # Normalise ZonedDateTime string e.g. "2026-08-22T10:37:19+00:00"
    return s
end

# ---------------------------------------------------------------------------
# Snapshot spec table covering all 27 archive types
# ---------------------------------------------------------------------------

struct _DbSnapshotSpec
    table::String
    key_mode::Symbol      # :pcs_slug, :game_slug, or :league_key
    year_col::String
    select_cols::String
    order_by::String
    extra_where::String
    drop_if_all_null::Tuple{Vararg{Symbol}}
    col_types::Dict{Symbol,Symbol}  # :str, :opt_str, :int, :opt_int, :union_int, :float, :opt_float, :union_float, :bool, :opt_bool, :date_str
end

const _DB_SNAPSHOT_SPECS = Dict{String,_DbSnapshotSpec}(
    "vg_riders" => _DbSnapshotSpec(
        "vg_riders",
        :game_slug,
        "year",
        "rider, team, startlist, points, cost, riderkey, value",
        "riderkey",
        "",
        (:value,),
        Dict(
            :rider => :str,
            :team => :str,
            :startlist => :str,
            :points => :float,
            :cost => :int,
            :riderkey => :str,
            :value => :opt_float,
        ),
    ),
    "vg_startlist" => _DbSnapshotSpec(
        "vg_startlist",
        :game_slug,
        "year",
        "race_number, race_name, rider, riderkey, team, cost, points, class, start_list",
        "race_number, riderkey",
        "",
        (),
        Dict(
            :race_number => :int,
            :race_name => :str,
            :rider => :str,
            :riderkey => :str,
            :team => :str,
            :cost => :int,
            :points => :opt_int,
            :class => :str,
            :start_list => :str,
        ),
    ),
    "vg_racelist" => _DbSnapshotSpec(
        "vg_racelist",
        :game_slug,
        "year",
        "race_number, deadline, name, category, namekey",
        "race_number",
        "",
        (),
        Dict(
            :race_number => :int,
            :deadline => :str,
            :name => :str,
            :category => :int,
            :namekey => :str,
        ),
    ),
    "vg_results" => _DbSnapshotSpec(
        "vg_results",
        :pcs_slug,
        "year",
        "rider, team, score, riderkey",
        "score DESC, riderkey",
        "",
        (),
        Dict(:rider => :str, :team => :str, :score => :int, :riderkey => :str),
    ),
    "vg_scoring" => _DbSnapshotSpec(
        "vg_scoring",
        :pcs_slug,
        "year",
        "field, position, points",
        "field, position",
        "",
        (),
        Dict(:field => :str, :position => :int, :points => :int),
    ),
    "vg_stage_riders" => _DbSnapshotSpec(
        "vg_stage_riders",
        :pcs_slug,
        "year",
        "rider, riderkey, team, cost, points, classraw, class, selected, value",
        "riderkey",
        "",
        (:classraw, :class, :selected, :value),
        Dict(
            :rider => :str,
            :riderkey => :str,
            :team => :str,
            :cost => :int,
            :points => :int,
            :classraw => :opt_str,
            :class => :opt_str,
            :selected => :opt_float,
            :value => :opt_float,
        ),
    ),
    "vg_stage_totals" => _DbSnapshotSpec(
        "vg_stage_totals",
        :pcs_slug,
        "year",
        "rider, team, score, riderkey",
        "score DESC, riderkey",
        "",
        (),
        Dict(:rider => :str, :team => :str, :score => :int, :riderkey => :str),
    ),
    "vg_stage_results" => _DbSnapshotSpec(
        "vg_stage_results",
        :pcs_slug,
        "year",
        "rider, team, score, riderkey, stage",
        "stage, score DESC, riderkey",
        "",
        (),
        Dict(
            :rider => :str,
            :team => :str,
            :score => :int,
            :riderkey => :str,
            :stage => :int,
        ),
    ),
    "pcs_results" => _DbSnapshotSpec(
        "pcs_results",
        :pcs_slug,
        "year",
        "position, rider, team, riderkey, in_breakaway, breakaway_km",
        "position, riderkey",
        "",
        (),
        Dict(
            :position => :int,
            :rider => :str,
            :team => :str,
            :riderkey => :str,
            :in_breakaway => :bool,
            :breakaway_km => :union_float,
        ),
    ),
    "pcs_stage_results" => _DbSnapshotSpec(
        "pcs_stage_results",
        :pcs_slug,
        "year",
        "riderkey, rider, team, position, stage",
        "stage, position, riderkey",
        "",
        (),
        Dict(
            :riderkey => :str,
            :rider => :str,
            :team => :str,
            :position => :int,
            :stage => :int,
        ),
    ),
    "pcs_gc_results" => _DbSnapshotSpec(
        "pcs_gc_results",
        :pcs_slug,
        "year",
        "position, rider, team, riderkey",
        "position, riderkey",
        "",
        (),
        Dict(:position => :int, :rider => :str, :team => :str, :riderkey => :str),
    ),
    "pcs_abandons" => _DbSnapshotSpec(
        "pcs_abandons",
        :pcs_slug,
        "year",
        "riderkey, rider, abandon_stage",
        "abandon_stage, riderkey",
        "",
        (),
        Dict(:riderkey => :str, :rider => :str, :abandon_stage => :int),
    ),
    "pcs_stage_profiles" => _DbSnapshotSpec(
        "pcs_stage_profiles",
        :pcs_slug,
        "year",
        "stage_number, stage_type, distance_km, profile_score, vertical_meters, " *
        "gradient_final_km, n_hc_climbs, n_cat1_climbs, n_intermediate_sprints, is_summit_finish",
        "stage_number",
        "",
        (),
        Dict(
            :stage_number => :int,
            :stage_type => :str,
            :distance_km => :float,
            :profile_score => :int,
            :vertical_meters => :int,
            :gradient_final_km => :float,
            :n_hc_climbs => :int,
            :n_cat1_climbs => :int,
            :n_intermediate_sprints => :int,
            :is_summit_finish => :bool,
        ),
    ),
    "pcs_seasons" => _DbSnapshotSpec(
        "pcs_seasons",
        :pcs_slug,
        "race_year",
        "season_year AS year, pcs_points, pcs_rank, riderkey",
        "riderkey, season_year",
        "",
        (),
        Dict(:year => :int, :pcs_points => :float, :pcs_rank => :int, :riderkey => :str),
    ),
    "pcs_specialty" => _DbSnapshotSpec(
        "pcs_specialty",
        :pcs_slug,
        "year",
        "rider, oneday, gc, tt, sprint, climber, riderkey, hills",
        "riderkey",
        "",
        (:hills,),
        Dict(
            :rider => :str,
            :oneday => :union_int,
            :gc => :union_int,
            :tt => :union_int,
            :sprint => :union_int,
            :climber => :union_int,
            :riderkey => :str,
            :hills => :union_int,
        ),
    ),
    "pcs_specialty_seasons" => _DbSnapshotSpec(
        "pcs_specialty_seasons",
        :pcs_slug,
        "race_year",
        "riderkey, specialty, season_year AS year, points",
        "riderkey, season_year, specialty",
        "",
        (),
        Dict(:riderkey => :str, :specialty => :str, :year => :int, :points => :float),
    ),
    "odds" => _DbSnapshotSpec(
        "odds",
        :pcs_slug,
        "year",
        "rider, odds, riderkey",
        "row_order",
        "market = 'winner'",
        (),
        Dict(:rider => :str, :odds => :float, :riderkey => :str),
    ),
    "odds_points" => _DbSnapshotSpec(
        "odds",
        :pcs_slug,
        "year",
        "rider, odds, riderkey",
        "row_order",
        "market = 'points'",
        (),
        Dict(:rider => :str, :odds => :float, :riderkey => :str),
    ),
    "odds_kom" => _DbSnapshotSpec(
        "odds",
        :pcs_slug,
        "year",
        "rider, odds, riderkey",
        "row_order",
        "market = 'kom'",
        (),
        Dict(:rider => :str, :odds => :float, :riderkey => :str),
    ),
    "odds_stagewin" => _DbSnapshotSpec(
        "odds",
        :pcs_slug,
        "year",
        "rider, odds, riderkey",
        "row_order",
        "market = 'stagewin'",
        (),
        Dict(:rider => :str, :odds => :float, :riderkey => :str),
    ),
    "oracle" => _DbSnapshotSpec(
        "oracle",
        :pcs_slug,
        "year",
        "rider, win_prob, riderkey",
        "win_prob DESC, riderkey",
        "market = 'winner'",
        (),
        Dict(:rider => :str, :win_prob => :float, :riderkey => :str),
    ),
    "oracle_points" => _DbSnapshotSpec(
        "oracle",
        :pcs_slug,
        "year",
        "rider, win_prob, riderkey",
        "win_prob DESC, riderkey",
        "market = 'points'",
        (),
        Dict(:rider => :str, :win_prob => :float, :riderkey => :str),
    ),
    "oracle_kom" => _DbSnapshotSpec(
        "oracle",
        :pcs_slug,
        "year",
        "rider, win_prob, riderkey",
        "win_prob DESC, riderkey",
        "market = 'kom'",
        (),
        Dict(:rider => :str, :win_prob => :float, :riderkey => :str),
    ),
    "predictions" => _DbSnapshotSpec(
        "predictions",
        :pcs_slug,
        "year",
        "rider, team, cost, riderkey, strength, uncertainty, " *
        "expected_vg_points, selection_frequency, chosen, win_prob, metadata",
        "riderkey",
        "stage = 0",
        (
            :strength,
            :uncertainty,
            :expected_vg_points,
            :selection_frequency,
            :chosen,
            :win_prob,
        ),
        Dict(
            :rider => :str,
            :team => :str,
            :cost => :int,
            :riderkey => :str,
            :strength => :opt_float,
            :uncertainty => :opt_float,
            :expected_vg_points => :opt_float,
            :selection_frequency => :opt_float,
            :chosen => :opt_bool,
            :win_prob => :opt_float,
            :metadata => :opt_str,
        ),
    ),
    "league/rosters" => _DbSnapshotSpec(
        "league_rosters",
        :league_key,
        "year",
        "username, teamname, teamid, race_number, race_name, rider, " *
        "rider_cost AS cost, rider_score AS score, race_score",
        "race_number, username, rider",
        "",
        (),
        Dict(
            :username => :str,
            :teamname => :str,
            :teamid => :str,
            :race_number => :int,
            :race_name => :str,
            :rider => :str,
            :cost => :opt_int,
            :score => :opt_float,
            :race_score => :float,
        ),
    ),
    "league/meta" => _DbSnapshotSpec(
        "league_catalogues c JOIN leagues l USING (game_slug, year, league_id)",
        :league_key,
        "c.year",
        "c.race_number, c.race_name, c.deadline, c.category, c.distance, " *
        "c.game_slug, c.league_id, l.series_type, COALESCE(l.game_id::text, '') AS game_id",
        "c.race_number",
        "",
        (),
        Dict(
            :race_number => :int,
            :race_name => :str,
            :deadline => :str,
            :category => :str,
            :distance => :str,
            :game_slug => :str,
            :league_id => :str,
            :series_type => :str,
            :game_id => :str,
        ),
    ),
    "league/winners" => _DbSnapshotSpec(
        "league_winners",
        :league_key,
        "year",
        "pcs_slug, year, race_number, username, teamname, score, snapshot_date",
        "race_number, pcs_slug",
        "",
        (),
        Dict(
            :pcs_slug => :str,
            :year => :int,
            :race_number => :int,
            :username => :str,
            :teamname => :str,
            :score => :float,
            :snapshot_date => :date_str,
        ),
    ),
)

const _PREDICTION_CORE_COLS = Set{Symbol}([
    :riderkey,
    :rider,
    :team,
    :cost,
    :strength,
    :uncertainty,
    :expected_vg_points,
    :selection_frequency,
    :chosen,
    :win_prob,
    :schema_version,
])

const _ODDS_MARKET_MAP = Dict{String,String}(
    "odds" => "winner",
    "odds_points" => "points",
    "odds_kom" => "kom",
    "odds_stagewin" => "stagewin",
)

const _MARKET_TO_ODDS_TYPE = Dict{String,String}(
    "winner" => "odds",
    "points" => "odds_points",
    "kom" => "odds_kom",
    "stagewin" => "odds_stagewin",
)

const _ORACLE_MARKET_MAP = Dict{String,String}(
    "oracle" => "winner",
    "oracle_points" => "points",
    "oracle_kom" => "kom",
)

function _db_spec(data_type::AbstractString)::_DbSnapshotSpec
    spec = get(_DB_SNAPSHOT_SPECS, String(data_type), nothing)
    spec === nothing && error("Unknown archive data type $(repr(data_type))")
    return spec
end

function _apply_col_types!(df::DataFrame, spec::_DbSnapshotSpec)
    for col in spec.drop_if_all_null
        if col in propertynames(df) && all(ismissing, df[!, col])
            select!(df, Not(col))
        end
    end
    for col in propertynames(df)
        kind = get(spec.col_types, col, nothing)
        kind === nothing && continue
        v = df[!, col]
        df[!, col] = if kind === :str
            _col_str(v)
        elseif kind === :opt_str
            _col_opt_str(v)
        elseif kind === :int
            _col_int(v)
        elseif kind === :opt_int
            _col_opt_int(v)
        elseif kind === :union_int
            _col_opt_int(v; keep_union = true)
        elseif kind === :float
            _col_float(v)
        elseif kind === :opt_float
            _col_opt_float(v)
        elseif kind === :union_float
            _col_opt_float(v; keep_union = true)
        elseif kind === :bool
            _col_bool(v)
        elseif kind === :opt_bool
            _col_opt_bool(v)
        elseif kind === :date_str
            _col_date_str(v)
        else
            v
        end
    end
    return df
end

function _narrow_json_column(vals::Vector{Any})
    has_miss = any(ismissing, vals)
    non_miss = [x for x in vals if !ismissing(x)]
    isempty(non_miss) && return fill(missing, length(vals))
    if all(x -> x isa Bool, non_miss)
        return has_miss ?
               Union{Missing,Bool}[ismissing(x) ? missing : Bool(x) for x in vals] :
               Bool[Bool(x) for x in vals]
    elseif all(x -> x isa Integer && !(x isa Bool), non_miss)
        return has_miss ?
               Union{Missing,Int}[ismissing(x) ? missing : Int(x) for x in vals] :
               Int[Int(x) for x in vals]
    elseif all(x -> x isa Real && !(x isa Bool), non_miss)
        return has_miss ?
               Union{Missing,Float64}[ismissing(x) ? missing : Float64(x) for x in vals] :
               Float64[Float64(x) for x in vals]
    elseif all(x -> x isa AbstractString, non_miss)
        return has_miss ?
               Union{Missing,String}[ismissing(x) ? missing : String(x) for x in vals] :
               String[String(x) for x in vals]
    end
    return vals
end

function _unpack_prediction_metadata!(df::DataFrame)
    :metadata in propertynames(df) || return df
    n = nrow(df)
    parsed = Vector{Dict{String,Any}}(undef, n)
    all_keys = Set{String}()
    for i = 1:n
        raw = df[i, :metadata]
        if ismissing(raw) || isempty(String(raw))
            parsed[i] = Dict{String,Any}()
        else
            obj = JSON3.read(String(raw))
            d = Dict{String,Any}()
            for (k, v) in pairs(obj)
                ks = String(k)
                d[ks] = v
                push!(all_keys, ks)
            end
            parsed[i] = d
        end
    end
    select!(df, Not(:metadata))
    existing = Set(propertynames(df))
    for k in sort!(collect(all_keys))
        sym = Symbol(k)
        sym in existing && continue
        vals = Vector{Any}(undef, n)
        for i = 1:n
            v = get(parsed[i], k, nothing)
            vals[i] = v === nothing ? missing : v
        end
        df[!, sym] = _narrow_json_column(vals)
    end
    return df
end

# ---------------------------------------------------------------------------
# Snapshot read / enumerate / exists / provenance
# ---------------------------------------------------------------------------

function _where_for_key(
    spec::_DbSnapshotSpec,
    key::AbstractString,
    year::Union{Int,Nothing},
)
    clauses = String[]
    params = Any[]
    prefix = occursin(" c JOIN ", spec.table) ? "c." : ""
    if spec.key_mode === :league_key
        game_slug, league_id = _split_league_key(key)
        push!(clauses, "$(prefix)game_slug = \$$(length(params) + 1)")
        push!(params, game_slug)
        push!(clauses, "$(prefix)league_id = \$$(length(params) + 1)")
        push!(params, league_id)
    else
        push!(clauses, "$(spec.key_mode) = \$$(length(params) + 1)")
        push!(params, String(key))
    end
    if year !== nothing
        push!(clauses, "$(spec.year_col) = \$$(length(params) + 1)")
        push!(params, Int(year))
    end
    if !isempty(spec.extra_where)
        push!(clauses, spec.extra_where)
    end
    return join(clauses, " AND "), params
end

"""
    db_load_snapshot(data_type, key, year) -> Union{DataFrame, Nothing}

Load one archive snapshot from PostgreSQL with exact Julia column types, or
return `nothing` when no rows exist.
"""
function db_load_snapshot(
    data_type::AbstractString,
    key::AbstractString,
    year::Int,
)::Union{DataFrame,Nothing}
    data_type == "predictions" && return load_predictions(key, year; stage = 0)
    spec = _db_spec(data_type)
    where_sql, params = _where_for_key(spec, key, year)
    sql = "SELECT $(spec.select_cols) FROM $(spec.table) WHERE $where_sql"
    isempty(spec.order_by) || (sql *= " ORDER BY $(spec.order_by)")
    conn = get_db_connection()
    df = DataFrame(LibPQ.execute(conn, sql, params))
    nrow(df) == 0 && return nothing
    _apply_col_types!(df, spec)
    return df
end

"""
    load_predictions(pcs_slug, year; stage=0, model_version=nothing) -> Union{DataFrame, Nothing}

Load predictions from the PostgreSQL `predictions` table for `(pcs_slug, year, stage)`,
unpacking diagnostic columns from `metadata` JSONB. When `model_version` is `nothing`,
selects the most recently written `model_version` for that `(pcs_slug, year, stage)`.
"""
function load_predictions(
    pcs_slug::AbstractString,
    year::Int;
    stage::Int = 0,
    model_version::Union{AbstractString,Nothing} = nothing,
)::Union{DataFrame,Nothing}
    conn = get_db_connection()
    ver = if model_version !== nothing
        String(model_version)
    else
        vdf = DataFrame(
            LibPQ.execute(
                conn,
                """
                SELECT model_version
                FROM predictions
                WHERE pcs_slug = \$1 AND year = \$2 AND stage = \$3
                GROUP BY model_version
                ORDER BY MAX(created_at) DESC, model_version DESC
                LIMIT 1
                """,
                [String(pcs_slug), Int(year), Int(stage)],
            ),
        )
        nrow(vdf) == 0 && return nothing
        String(vdf[1, :model_version])
    end

    spec = _db_spec("predictions")
    df = DataFrame(
        LibPQ.execute(
            conn,
            """
            SELECT $(spec.select_cols)
            FROM predictions
            WHERE pcs_slug = \$1 AND year = \$2 AND stage = \$3 AND model_version = \$4
            ORDER BY riderkey
            """,
            [String(pcs_slug), Int(year), Int(stage), ver],
        ),
    )
    nrow(df) == 0 && return nothing
    _apply_col_types!(df, spec)
    _unpack_prediction_metadata!(df)
    return df
end

function db_has_snapshot(data_type::AbstractString, key::AbstractString, year::Int)::Bool
    spec = _db_spec(data_type)
    where_sql, params = _where_for_key(spec, key, year)
    sql = "SELECT 1 FROM $(spec.table) WHERE $where_sql LIMIT 1"
    df = DataFrame(LibPQ.execute(get_db_connection(), sql, params))
    return nrow(df) > 0
end

function db_archive_races(data_type::AbstractString)::Vector{String}
    spec = get(_DB_SNAPSHOT_SPECS, String(data_type), nothing)
    spec === nothing && return String[]
    where = isempty(spec.extra_where) ? "" : " WHERE $(spec.extra_where)"
    prefix = occursin(" c JOIN ", spec.table) ? "c." : ""
    sql = if spec.key_mode === :league_key
        "SELECT DISTINCT $(prefix)game_slug || '_' || $(prefix)league_id AS k FROM $(spec.table)$where ORDER BY 1"
    else
        "SELECT DISTINCT $(spec.key_mode) AS k FROM $(spec.table)$where ORDER BY 1"
    end
    df = DataFrame(LibPQ.execute(get_db_connection(), sql))
    return nrow(df) == 0 ? String[] : sort!(_col_str(df[!, :k]))
end

function db_archive_years(data_type::AbstractString, key::AbstractString)::Vector{Int}
    spec = get(_DB_SNAPSHOT_SPECS, String(data_type), nothing)
    spec === nothing && return Int[]
    where_sql, params = _where_for_key(spec, key, nothing)
    sql = "SELECT DISTINCT $(spec.year_col) AS yr FROM $(spec.table) WHERE $where_sql ORDER BY 1"
    df = DataFrame(LibPQ.execute(get_db_connection(), sql, params))
    return nrow(df) == 0 ? Int[] : _col_int(df[!, :yr])
end

function db_archive_provenance(
    data_type::AbstractString,
    key::AbstractString,
    year::Int,
)::Union{Dict{String,String},Nothing}
    df = DataFrame(
        LibPQ.execute(
            get_db_connection(),
            """
            SELECT data_type, schema_version, started_at, host, source_url
            FROM fetch_runs
            WHERE data_type = \$1 AND entity_key = \$2 AND year = \$3
            ORDER BY started_at DESC
            LIMIT 1
            """,
            [String(data_type), String(key), Int(year)],
        ),
    )
    nrow(df) == 0 && return nothing
    r = df[1, :]
    prov = Dict{String,String}(
        "data_type" => _sql_str(r.data_type, String(data_type)),
        "fetched_at" => _format_pg_timestamp(r.started_at),
        "machine" => _sql_str(r.host, "unknown"),
        "source_url" => _sql_str(r.source_url, ""),
    )
    if !ismissing(r.schema_version)
        prov["schema_version"] = string(Int(r.schema_version))
    end
    return prov
end

# ---------------------------------------------------------------------------
# Provenance logging (`fetch_runs`)
# ---------------------------------------------------------------------------

function _insert_snapshot_run(
    conn::LibPQ.Connection,
    data_type::AbstractString,
    key::AbstractString,
    year::Int,
    schema_version::Int;
    source_url::AbstractString = "",
    detail::AbstractString = "",
)::Int64
    df = DataFrame(
        LibPQ.execute(
            conn,
            """
            INSERT INTO fetch_runs (
                external_run_id, phase, data_type, entity_key, year,
                schema_version, started_at, finished_at, status, host,
                source_url, items, detail
            )
            VALUES (NULL, 'julia-snapshot', \$1, \$2, \$3, \$4, now(), now(), 'ok', \$5, \$6, '[]'::jsonb, \$7)
            RETURNING run_id
            """,
            [
                String(data_type),
                String(key),
                Int(year),
                Int(schema_version),
                gethostname(),
                String(source_url),
                String(detail),
            ],
        ),
    )
    return Int64(df[1, :run_id])
end

function db_write_run_record(r)
    conn = get_db_connection()
    started = Dates.format(r.started_at, "yyyy-mm-ddTHH:MM:SS") * "+00:00"
    finished = Dates.format(r.finished_at, "yyyy-mm-ddTHH:MM:SS") * "+00:00"
    LibPQ.execute(
        conn,
        """
        INSERT INTO fetch_runs (
            external_run_id, phase, started_at, finished_at,
            status, host, source_url, items, detail
        )
        VALUES (\$1, \$2, \$3::timestamptz, \$4::timestamptz, \$5, \$6, '', \$7::jsonb, \$8)
        ON CONFLICT (external_run_id, phase) WHERE external_run_id IS NOT NULL
        DO UPDATE SET
            started_at = EXCLUDED.started_at,
            finished_at = EXCLUDED.finished_at,
            status = EXCLUDED.status,
            host = EXCLUDED.host,
            items = EXCLUDED.items,
            detail = EXCLUDED.detail
        """,
        [
            String(r.run_id),
            String(r.phase),
            started,
            finished,
            String(r.status),
            String(r.host),
            JSON3.write(r.items),
            String(r.detail),
        ],
    )
    return "postgres:fetch_runs:$(r.run_id)-$(r.phase)"
end

function db_read_run_log(;
    months::Vector{Date} = [Dates.today(), Dates.today() - Dates.Month(1)],
)
    empty_df = DataFrame(
        run_id = String[],
        phase = String[],
        started_at = String[],
        finished_at = String[],
        status = String[],
        host = String[],
        items = String[],
        detail = String[],
    )
    isempty(months) && return empty_df
    month_starts = unique([Date(Dates.year(m), Dates.month(m), 1) for m in months])
    placeholders = join(["\$$i::date" for i = 1:length(month_starts)], ", ")
    sql = """
    SELECT external_run_id, phase,
           to_char(started_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS') AS started_at,
           COALESCE(to_char(finished_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS'), '') AS finished_at,
           status, host, items::text AS items, detail
    FROM fetch_runs
    WHERE external_run_id IS NOT NULL
      AND phase NOT IN ('arrow-snapshot', 'julia-snapshot')
      AND date_trunc('month', started_at AT TIME ZONE 'UTC')::date IN ($placeholders)
    ORDER BY started_at DESC
    """
    df = DataFrame(
        LibPQ.execute(get_db_connection(), sql, [string(d) for d in month_starts]),
    )
    nrow(df) == 0 && return empty_df
    items_strs = String[]
    for raw in df[!, :items]
        arr = ismissing(raw) ? String[] : [String(x) for x in JSON3.read(String(raw))]
        push!(items_strs, join(arr, " "))
    end
    return DataFrame(
        run_id = _col_str(df[!, :external_run_id]),
        phase = _col_str(df[!, :phase]),
        started_at = _col_str(df[!, :started_at]),
        finished_at = _col_str(df[!, :finished_at]),
        status = _col_str(df[!, :status]),
        host = _col_str(df[!, :host]),
        items = items_strs,
        detail = _col_str(df[!, :detail]),
    )
end

# ---------------------------------------------------------------------------
# Snapshot writers (transactional upserts with `fetch_runs` provenance)
# ---------------------------------------------------------------------------

function _row_get(row, col::Symbol, default = missing)
    return hasproperty(row, col) ? getproperty(row, col) : default
end

"""
    save_predictions(df, pcs_slug, year; stage=0, model_version="v2",
                     source_url="", detail="") -> Int64

Upsert prediction rows into PostgreSQL `predictions` for `(pcs_slug, year,
model_version, stage)` inside a transaction, storing all diagnostic columns
outside the core schema losslessly in `metadata` JSONB and logging to
`fetch_runs`. Returns the inserted `run_id`.

Supports both overall/one-day rows (`stage = 0`) and 2027 per-stage rows
(`stage >= 1`).
"""
function save_predictions(
    df::DataFrame,
    pcs_slug::AbstractString,
    year::Int;
    stage::Int = 0,
    model_version::AbstractString = "v2",
    source_url::AbstractString = "",
    detail::AbstractString = "",
)::Int64
    spec = ARCHIVE_TYPES["predictions"]
    nrow(df) > 0 || error(
        "save_predictions: refusing to write an empty predictions frame for $pcs_slug $year (stage=$stage)",
    )
    if stage == 0
        missing_cols = missing_mandatory_columns("predictions", df)
        isempty(missing_cols) || error(
            "save_predictions: predictions frame for $pcs_slug $year is missing mandatory columns $missing_cols",
        )
        hollow_cols = hollow_mandatory_columns("predictions", df)
        isempty(hollow_cols) || error(
            "save_predictions: predictions frame for $pcs_slug $year has hollow mandatory columns $hollow_cols",
        )
    else
        req = [:riderkey, :rider, :cost]
        miss = setdiff(req, propertynames(df))
        isempty(miss) || error(
            "save_predictions (stage $stage): frame for $pcs_slug $year is missing columns $miss",
        )
    end

    extra_cols = [c for c in propertynames(df) if !(c in _PREDICTION_CORE_COLS)]
    ver = String(model_version)

    return db_transaction() do conn
        run_id = _insert_snapshot_run(
            conn,
            "predictions",
            pcs_slug,
            year,
            spec.version;
            source_url = source_url,
            detail = isempty(detail) ? "stage=$stage model_version=$ver" : detail,
        )
        LibPQ.execute(
            conn,
            "DELETE FROM predictions WHERE pcs_slug = \$1 AND year = \$2 AND model_version = \$3 AND stage = \$4",
            [String(pcs_slug), Int(year), ver, Int(stage)],
        )
        sql = """
        INSERT INTO predictions (
            pcs_slug, year, model_version, stage, riderkey, rider, team,
            cost, strength, uncertainty, expected_vg_points,
            selection_frequency, chosen, win_prob, metadata,
            created_at, run_id
        )
        VALUES (
            \$1, \$2, \$3, \$4, \$5, \$6, \$7,
            \$8, \$9, \$10, \$11,
            \$12, \$13, \$14, \$15::jsonb,
            now(), \$16
        )
        ON CONFLICT (pcs_slug, year, model_version, stage, riderkey)
        DO UPDATE SET
            rider = EXCLUDED.rider,
            team = EXCLUDED.team,
            cost = EXCLUDED.cost,
            strength = EXCLUDED.strength,
            uncertainty = EXCLUDED.uncertainty,
            expected_vg_points = EXCLUDED.expected_vg_points,
            selection_frequency = EXCLUDED.selection_frequency,
            chosen = EXCLUDED.chosen,
            win_prob = EXCLUDED.win_prob,
            metadata = EXCLUDED.metadata,
            created_at = EXCLUDED.created_at,
            run_id = EXCLUDED.run_id
        """
        for r in eachrow(df)
            meta = Dict{String,Any}()
            for c in extra_cols
                meta[String(c)] = _json_safe(getproperty(r, c))
            end
            LibPQ.execute(
                conn,
                sql,
                [
                    String(pcs_slug),
                    Int(year),
                    ver,
                    Int(stage),
                    _sql_str(r.riderkey),
                    _sql_str(r.rider),
                    _sql_str(_row_get(r, :team, "")),
                    _sql_int(r.cost),
                    _sql_float(_row_get(r, :strength)),
                    _sql_float(_row_get(r, :uncertainty)),
                    _sql_float(_row_get(r, :expected_vg_points)),
                    _sql_float(_row_get(r, :selection_frequency)),
                    _sql_bool(_row_get(r, :chosen)),
                    _sql_float(_row_get(r, :win_prob)),
                    JSON3.write(meta),
                    run_id,
                ],
            )
        end
        return run_id
    end
end

"""
    db_save_snapshot(df, data_type, key, year; source_url="", status="final") -> Int64

Persist one archive snapshot DataFrame to PostgreSQL inside a transaction,
recording provenance in `fetch_runs`. Returns the inserted `run_id`.
"""
function db_save_snapshot(
    df::DataFrame,
    data_type::AbstractString,
    key::AbstractString,
    year::Int;
    source_url::AbstractString = "",
    status::AbstractString = "final",
)::Int64
    dt = String(data_type)
    spec = ARCHIVE_TYPES[dt]
    if dt == "predictions"
        return save_predictions(
            df,
            key,
            year;
            stage = 0,
            model_version = "v$(spec.version)",
            source_url = source_url,
        )
    end

    return db_transaction() do conn
        run_id =
            _insert_snapshot_run(conn, dt, key, year, spec.version; source_url = source_url)

        if dt == "vg_riders"
            LibPQ.execute(
                conn,
                "DELETE FROM vg_riders WHERE game_slug = \$1 AND year = \$2",
                [String(key), Int(year)],
            )
            sql = """
            INSERT INTO vg_riders (game_slug, year, riderkey, rider, team, cost, points, startlist, value, run_id)
            VALUES (\$1, \$2, \$3, \$4, \$5, \$6, \$7, \$8, \$9, \$10)
            ON CONFLICT (game_slug, year, riderkey) DO UPDATE SET
                rider = EXCLUDED.rider, team = EXCLUDED.team, cost = EXCLUDED.cost,
                points = EXCLUDED.points, startlist = EXCLUDED.startlist,
                value = EXCLUDED.value, run_id = EXCLUDED.run_id
            """
            for r in eachrow(df)
                LibPQ.execute(
                    conn,
                    sql,
                    [
                        String(key),
                        Int(year),
                        _sql_str(r.riderkey),
                        _sql_str(r.rider),
                        _sql_str(_row_get(r, :team, "")),
                        _sql_int(r.cost),
                        coalesce(_sql_int(_row_get(r, :points, 0)), 0),
                        _sql_str(_row_get(r, :startlist, "")),
                        _sql_float(_row_get(r, :value)),
                        run_id,
                    ],
                )
            end

        elseif dt == "vg_startlist"
            LibPQ.execute(
                conn,
                "DELETE FROM vg_startlist WHERE game_slug = \$1 AND year = \$2",
                [String(key), Int(year)],
            )
            sql = """
            INSERT INTO vg_startlist (game_slug, year, race_number, race_name, riderkey, rider, team, cost, points, class, start_list, run_id)
            VALUES (\$1, \$2, \$3, \$4, \$5, \$6, \$7, \$8, \$9, \$10, \$11, \$12)
            ON CONFLICT (game_slug, year, race_number, riderkey) DO UPDATE SET
                race_name = EXCLUDED.race_name, rider = EXCLUDED.rider, team = EXCLUDED.team,
                cost = EXCLUDED.cost, points = EXCLUDED.points, class = EXCLUDED.class,
                start_list = EXCLUDED.start_list, run_id = EXCLUDED.run_id
            """
            for r in eachrow(df)
                LibPQ.execute(
                    conn,
                    sql,
                    [
                        String(key),
                        Int(year),
                        _sql_int(r.race_number),
                        _sql_str(_row_get(r, :race_name, "Race $(r.race_number)")),
                        _sql_str(r.riderkey),
                        _sql_str(r.rider),
                        _sql_str(_row_get(r, :team, "")),
                        _sql_int(r.cost),
                        _sql_int(_row_get(r, :points)),
                        _sql_str(_row_get(r, :class, "")),
                        _sql_str(_row_get(r, :start_list, "")),
                        run_id,
                    ],
                )
            end

        elseif dt == "vg_racelist"
            LibPQ.execute(
                conn,
                "DELETE FROM vg_racelist WHERE game_slug = \$1 AND year = \$2",
                [String(key), Int(year)],
            )
            sql = """
            INSERT INTO vg_racelist (game_slug, year, race_number, name, namekey, deadline, category, run_id)
            VALUES (\$1, \$2, \$3, \$4, \$5, \$6, \$7, \$8)
            ON CONFLICT (game_slug, year, race_number) DO UPDATE SET
                name = EXCLUDED.name, namekey = EXCLUDED.namekey, deadline = EXCLUDED.deadline,
                category = EXCLUDED.category, run_id = EXCLUDED.run_id
            """
            for r in eachrow(df)
                LibPQ.execute(
                    conn,
                    sql,
                    [
                        String(key),
                        Int(year),
                        _sql_int(r.race_number),
                        _sql_str(r.name),
                        _sql_str(r.namekey),
                        _sql_str(r.deadline),
                        _sql_int(r.category),
                        run_id,
                    ],
                )
            end

        elseif dt == "vg_results"
            LibPQ.execute(
                conn,
                "DELETE FROM vg_results WHERE pcs_slug = \$1 AND year = \$2",
                [String(key), Int(year)],
            )
            sql = """
            INSERT INTO vg_results (pcs_slug, year, riderkey, rider, team, score, status, run_id)
            VALUES (\$1, \$2, \$3, \$4, \$5, \$6, \$7, \$8)
            ON CONFLICT (pcs_slug, year, riderkey) DO UPDATE SET
                rider = EXCLUDED.rider, team = EXCLUDED.team, score = EXCLUDED.score,
                status = EXCLUDED.status, run_id = EXCLUDED.run_id
            """
            for r in eachrow(df)
                LibPQ.execute(
                    conn,
                    sql,
                    [
                        String(key),
                        Int(year),
                        _sql_str(r.riderkey),
                        _sql_str(r.rider),
                        _sql_str(_row_get(r, :team, "")),
                        _sql_int(r.score),
                        String(status),
                        run_id,
                    ],
                )
            end

        elseif dt == "vg_scoring"
            LibPQ.execute(
                conn,
                "DELETE FROM vg_scoring WHERE pcs_slug = \$1 AND year = \$2",
                [String(key), Int(year)],
            )
            sql = """
            INSERT INTO vg_scoring (pcs_slug, year, field, position, points, run_id)
            VALUES (\$1, \$2, \$3, \$4, \$5, \$6)
            ON CONFLICT (pcs_slug, year, field, position) DO UPDATE SET
                points = EXCLUDED.points, run_id = EXCLUDED.run_id
            """
            for r in eachrow(df)
                LibPQ.execute(
                    conn,
                    sql,
                    [
                        String(key),
                        Int(year),
                        _sql_str(r.field),
                        _sql_int(r.position),
                        _sql_int(r.points),
                        run_id,
                    ],
                )
            end

        elseif dt == "vg_stage_riders"
            LibPQ.execute(
                conn,
                "DELETE FROM vg_stage_riders WHERE pcs_slug = \$1 AND year = \$2",
                [String(key), Int(year)],
            )
            sql = """
            INSERT INTO vg_stage_riders (pcs_slug, year, riderkey, rider, team, cost, points, classraw, class, selected, value, run_id)
            VALUES (\$1, \$2, \$3, \$4, \$5, \$6, \$7, \$8, \$9, \$10, \$11, \$12)
            ON CONFLICT (pcs_slug, year, riderkey) DO UPDATE SET
                rider = EXCLUDED.rider, team = EXCLUDED.team, cost = EXCLUDED.cost,
                points = EXCLUDED.points, classraw = EXCLUDED.classraw, class = EXCLUDED.class,
                selected = EXCLUDED.selected, value = EXCLUDED.value, run_id = EXCLUDED.run_id
            """
            for r in eachrow(df)
                LibPQ.execute(
                    conn,
                    sql,
                    [
                        String(key),
                        Int(year),
                        _sql_str(r.riderkey),
                        _sql_str(r.rider),
                        _sql_str(_row_get(r, :team, "")),
                        _sql_int(r.cost),
                        coalesce(_sql_int(_row_get(r, :points, 0)), 0),
                        _sql_opt_str(_row_get(r, :classraw)),
                        _sql_opt_str(_row_get(r, :class)),
                        _sql_float(_row_get(r, :selected)),
                        _sql_float(_row_get(r, :value)),
                        run_id,
                    ],
                )
            end

        elseif dt == "vg_stage_totals"
            LibPQ.execute(
                conn,
                "DELETE FROM vg_stage_totals WHERE pcs_slug = \$1 AND year = \$2",
                [String(key), Int(year)],
            )
            sql = """
            INSERT INTO vg_stage_totals (pcs_slug, year, riderkey, rider, team, score, status, run_id)
            VALUES (\$1, \$2, \$3, \$4, \$5, \$6, \$7, \$8)
            ON CONFLICT (pcs_slug, year, riderkey) DO UPDATE SET
                rider = EXCLUDED.rider, team = EXCLUDED.team, score = EXCLUDED.score,
                status = EXCLUDED.status, run_id = EXCLUDED.run_id
            """
            for r in eachrow(df)
                LibPQ.execute(
                    conn,
                    sql,
                    [
                        String(key),
                        Int(year),
                        _sql_str(r.riderkey),
                        _sql_str(r.rider),
                        _sql_str(_row_get(r, :team, "")),
                        _sql_int(r.score),
                        String(status),
                        run_id,
                    ],
                )
            end

        elseif dt == "vg_stage_results"
            LibPQ.execute(
                conn,
                "DELETE FROM vg_stage_results WHERE pcs_slug = \$1 AND year = \$2",
                [String(key), Int(year)],
            )
            sql = """
            INSERT INTO vg_stage_results (pcs_slug, year, stage, riderkey, rider, team, score, status, run_id)
            VALUES (\$1, \$2, \$3, \$4, \$5, \$6, \$7, \$8, \$9)
            ON CONFLICT (pcs_slug, year, stage, riderkey) DO UPDATE SET
                rider = EXCLUDED.rider, team = EXCLUDED.team, score = EXCLUDED.score,
                status = EXCLUDED.status, run_id = EXCLUDED.run_id
            """
            for r in eachrow(df)
                LibPQ.execute(
                    conn,
                    sql,
                    [
                        String(key),
                        Int(year),
                        _sql_int(r.stage),
                        _sql_str(r.riderkey),
                        _sql_str(r.rider),
                        _sql_str(_row_get(r, :team, "")),
                        _sql_int(r.score),
                        String(status),
                        run_id,
                    ],
                )
            end

        elseif dt == "pcs_results"
            LibPQ.execute(
                conn,
                "DELETE FROM pcs_results WHERE pcs_slug = \$1 AND year = \$2",
                [String(key), Int(year)],
            )
            sql = """
            INSERT INTO pcs_results (pcs_slug, year, riderkey, rider, team, position, in_breakaway, breakaway_km, run_id)
            VALUES (\$1, \$2, \$3, \$4, \$5, \$6, \$7, \$8, \$9)
            ON CONFLICT (pcs_slug, year, riderkey) DO UPDATE SET
                rider = EXCLUDED.rider, team = EXCLUDED.team, position = EXCLUDED.position,
                in_breakaway = EXCLUDED.in_breakaway, breakaway_km = EXCLUDED.breakaway_km,
                run_id = EXCLUDED.run_id
            """
            for r in eachrow(df)
                LibPQ.execute(
                    conn,
                    sql,
                    [
                        String(key),
                        Int(year),
                        _sql_str(r.riderkey),
                        _sql_str(r.rider),
                        _sql_str(_row_get(r, :team, "")),
                        _sql_int(r.position),
                        coalesce(_sql_bool(_row_get(r, :in_breakaway, false)), false),
                        _sql_float(_row_get(r, :breakaway_km)),
                        run_id,
                    ],
                )
            end

        elseif dt == "pcs_stage_results"
            LibPQ.execute(
                conn,
                "DELETE FROM pcs_stage_results WHERE pcs_slug = \$1 AND year = \$2",
                [String(key), Int(year)],
            )
            sql = """
            INSERT INTO pcs_stage_results (pcs_slug, year, stage, riderkey, rider, team, position, run_id)
            VALUES (\$1, \$2, \$3, \$4, \$5, \$6, \$7, \$8)
            ON CONFLICT (pcs_slug, year, stage, riderkey) DO UPDATE SET
                rider = EXCLUDED.rider, team = EXCLUDED.team, position = EXCLUDED.position,
                run_id = EXCLUDED.run_id
            """
            for r in eachrow(df)
                LibPQ.execute(
                    conn,
                    sql,
                    [
                        String(key),
                        Int(year),
                        _sql_int(r.stage),
                        _sql_str(r.riderkey),
                        _sql_str(r.rider),
                        _sql_str(_row_get(r, :team, "")),
                        _sql_int(r.position),
                        run_id,
                    ],
                )
            end

        elseif dt == "pcs_gc_results"
            LibPQ.execute(
                conn,
                "DELETE FROM pcs_gc_results WHERE pcs_slug = \$1 AND year = \$2",
                [String(key), Int(year)],
            )
            sql = """
            INSERT INTO pcs_gc_results (pcs_slug, year, riderkey, rider, team, position, run_id)
            VALUES (\$1, \$2, \$3, \$4, \$5, \$6, \$7)
            ON CONFLICT (pcs_slug, year, riderkey) DO UPDATE SET
                rider = EXCLUDED.rider, team = EXCLUDED.team, position = EXCLUDED.position,
                run_id = EXCLUDED.run_id
            """
            for r in eachrow(df)
                LibPQ.execute(
                    conn,
                    sql,
                    [
                        String(key),
                        Int(year),
                        _sql_str(r.riderkey),
                        _sql_str(r.rider),
                        _sql_str(_row_get(r, :team, "")),
                        _sql_int(r.position),
                        run_id,
                    ],
                )
            end

        elseif dt == "pcs_abandons"
            LibPQ.execute(
                conn,
                "DELETE FROM pcs_abandons WHERE pcs_slug = \$1 AND year = \$2",
                [String(key), Int(year)],
            )
            sql = """
            INSERT INTO pcs_abandons (pcs_slug, year, riderkey, rider, abandon_stage, run_id)
            VALUES (\$1, \$2, \$3, \$4, \$5, \$6)
            ON CONFLICT (pcs_slug, year, riderkey) DO UPDATE SET
                rider = EXCLUDED.rider, abandon_stage = EXCLUDED.abandon_stage,
                run_id = EXCLUDED.run_id
            """
            for r in eachrow(df)
                LibPQ.execute(
                    conn,
                    sql,
                    [
                        String(key),
                        Int(year),
                        _sql_str(r.riderkey),
                        _sql_str(r.rider),
                        _sql_int(r.abandon_stage),
                        run_id,
                    ],
                )
            end

        elseif dt == "pcs_stage_profiles"
            LibPQ.execute(
                conn,
                "DELETE FROM pcs_stage_profiles WHERE pcs_slug = \$1 AND year = \$2",
                [String(key), Int(year)],
            )
            sql = """
            INSERT INTO pcs_stage_profiles (
                pcs_slug, year, stage_number, stage_type, distance_km,
                profile_score, vertical_meters, gradient_final_km,
                n_hc_climbs, n_cat1_climbs, n_intermediate_sprints,
                is_summit_finish, run_id
            )
            VALUES (\$1, \$2, \$3, \$4, \$5, \$6, \$7, \$8, \$9, \$10, \$11, \$12, \$13)
            ON CONFLICT (pcs_slug, year, stage_number) DO UPDATE SET
                stage_type = EXCLUDED.stage_type, distance_km = EXCLUDED.distance_km,
                profile_score = EXCLUDED.profile_score, vertical_meters = EXCLUDED.vertical_meters,
                gradient_final_km = EXCLUDED.gradient_final_km, n_hc_climbs = EXCLUDED.n_hc_climbs,
                n_cat1_climbs = EXCLUDED.n_cat1_climbs,
                n_intermediate_sprints = EXCLUDED.n_intermediate_sprints,
                is_summit_finish = EXCLUDED.is_summit_finish, run_id = EXCLUDED.run_id
            """
            for r in eachrow(df)
                LibPQ.execute(
                    conn,
                    sql,
                    [
                        String(key),
                        Int(year),
                        _sql_int(r.stage_number),
                        _sql_str(r.stage_type),
                        _sql_float(r.distance_km),
                        _sql_int(r.profile_score),
                        _sql_int(r.vertical_meters),
                        _sql_float(r.gradient_final_km),
                        _sql_int(r.n_hc_climbs),
                        _sql_int(r.n_cat1_climbs),
                        _sql_int(r.n_intermediate_sprints),
                        _sql_bool(r.is_summit_finish),
                        run_id,
                    ],
                )
            end

        elseif dt == "pcs_seasons"
            LibPQ.execute(
                conn,
                "DELETE FROM pcs_seasons WHERE pcs_slug = \$1 AND race_year = \$2",
                [String(key), Int(year)],
            )
            sql = """
            INSERT INTO pcs_seasons (pcs_slug, race_year, riderkey, season_year, pcs_points, pcs_rank, run_id)
            VALUES (\$1, \$2, \$3, \$4, \$5, \$6, \$7)
            ON CONFLICT (pcs_slug, race_year, riderkey, season_year) DO UPDATE SET
                pcs_points = EXCLUDED.pcs_points, pcs_rank = EXCLUDED.pcs_rank, run_id = EXCLUDED.run_id
            """
            for r in eachrow(df)
                LibPQ.execute(
                    conn,
                    sql,
                    [
                        String(key),
                        Int(year),
                        _sql_str(r.riderkey),
                        _sql_int(r.year),
                        _sql_float(r.pcs_points),
                        _sql_int(r.pcs_rank),
                        run_id,
                    ],
                )
            end

        elseif dt == "pcs_specialty"
            LibPQ.execute(
                conn,
                "DELETE FROM pcs_specialty WHERE pcs_slug = \$1 AND year = \$2",
                [String(key), Int(year)],
            )
            sql = """
            INSERT INTO pcs_specialty (pcs_slug, year, riderkey, rider, oneday, gc, tt, sprint, climber, hills, run_id)
            VALUES (\$1, \$2, \$3, \$4, \$5, \$6, \$7, \$8, \$9, \$10, \$11)
            ON CONFLICT (pcs_slug, year, riderkey) DO UPDATE SET
                rider = EXCLUDED.rider, oneday = EXCLUDED.oneday, gc = EXCLUDED.gc,
                tt = EXCLUDED.tt, sprint = EXCLUDED.sprint, climber = EXCLUDED.climber,
                hills = EXCLUDED.hills, run_id = EXCLUDED.run_id
            """
            for r in eachrow(df)
                LibPQ.execute(
                    conn,
                    sql,
                    [
                        String(key),
                        Int(year),
                        _sql_str(r.riderkey),
                        _sql_str(r.rider),
                        _sql_int(_row_get(r, :oneday)),
                        _sql_int(_row_get(r, :gc)),
                        _sql_int(_row_get(r, :tt)),
                        _sql_int(_row_get(r, :sprint)),
                        _sql_int(_row_get(r, :climber)),
                        _sql_int(_row_get(r, :hills)),
                        run_id,
                    ],
                )
            end

        elseif dt == "pcs_specialty_seasons"
            LibPQ.execute(
                conn,
                "DELETE FROM pcs_specialty_seasons WHERE pcs_slug = \$1 AND race_year = \$2",
                [String(key), Int(year)],
            )
            sql = """
            INSERT INTO pcs_specialty_seasons (pcs_slug, race_year, riderkey, season_year, specialty, points, run_id)
            VALUES (\$1, \$2, \$3, \$4, \$5, \$6, \$7)
            ON CONFLICT (pcs_slug, race_year, riderkey, season_year, specialty) DO UPDATE SET
                points = EXCLUDED.points, run_id = EXCLUDED.run_id
            """
            for r in eachrow(df)
                LibPQ.execute(
                    conn,
                    sql,
                    [
                        String(key),
                        Int(year),
                        _sql_str(r.riderkey),
                        _sql_int(r.year),
                        _sql_str(r.specialty),
                        _sql_float(r.points),
                        run_id,
                    ],
                )
            end

        elseif haskey(_ODDS_MARKET_MAP, dt)
            market = _ODDS_MARKET_MAP[dt]
            LibPQ.execute(
                conn,
                "DELETE FROM odds WHERE pcs_slug = \$1 AND year = \$2 AND market = \$3",
                [String(key), Int(year), market],
            )
            sql = """
            INSERT INTO odds (pcs_slug, year, market, row_order, riderkey, rider, odds, run_id)
            VALUES (\$1, \$2, \$3, \$4, \$5, \$6, \$7, \$8)
            ON CONFLICT (pcs_slug, year, market, row_order) DO UPDATE SET
                riderkey = EXCLUDED.riderkey, rider = EXCLUDED.rider,
                odds = EXCLUDED.odds, run_id = EXCLUDED.run_id
            """
            for (idx, r) in enumerate(eachrow(df))
                printed = _sql_str(r.rider)
                # Preserve immutable printed rider name and raw createkey(rider).
                rk = createkey(printed)
                LibPQ.execute(
                    conn,
                    sql,
                    [
                        String(key),
                        Int(year),
                        market,
                        idx - 1,
                        rk,
                        printed,
                        _sql_float(r.odds),
                        run_id,
                    ],
                )
            end

        elseif haskey(_ORACLE_MARKET_MAP, dt)
            market = _ORACLE_MARKET_MAP[dt]
            LibPQ.execute(
                conn,
                "DELETE FROM oracle WHERE pcs_slug = \$1 AND year = \$2 AND market = \$3",
                [String(key), Int(year), market],
            )
            sql = """
            INSERT INTO oracle (pcs_slug, year, market, riderkey, rider, win_prob, run_id)
            VALUES (\$1, \$2, \$3, \$4, \$5, \$6, \$7)
            ON CONFLICT (pcs_slug, year, market, riderkey) DO UPDATE SET
                rider = EXCLUDED.rider, win_prob = EXCLUDED.win_prob, run_id = EXCLUDED.run_id
            """
            for r in eachrow(df)
                printed = _sql_str(r.rider)
                rk = createkey(printed)
                LibPQ.execute(
                    conn,
                    sql,
                    [
                        String(key),
                        Int(year),
                        market,
                        rk,
                        printed,
                        _sql_float(r.win_prob),
                        run_id,
                    ],
                )
            end

        elseif dt == "league/winners"
            game_slug, league_id = _split_league_key(key)
            LibPQ.execute(
                conn,
                "DELETE FROM league_winners WHERE game_slug = \$1 AND year = \$2 AND league_id = \$3",
                [game_slug, Int(year), league_id],
            )
            _upsert_league_winner_rows!(conn, df, game_slug, Int(year), league_id, run_id)

        elseif dt == "league/meta"
            game_slug, league_id = _split_league_key(key)
            series_type =
                nrow(df) > 0 ? _sql_str(df[1, :series_type], "classics") : "classics"
            gid_raw = nrow(df) > 0 ? _row_get(df[1, :], :game_id, "") : ""
            gid = tryparse(Int, strip(string(coalesce(gid_raw, ""))))
            LibPQ.execute(
                conn,
                """
                INSERT INTO leagues (game_slug, year, league_id, series_type, game_id)
                VALUES (\$1, \$2, \$3, \$4, \$5)
                ON CONFLICT (game_slug, year, league_id) DO UPDATE SET
                    series_type = EXCLUDED.series_type, game_id = EXCLUDED.game_id, updated_at = now()
                """,
                [
                    game_slug,
                    Int(year),
                    league_id,
                    series_type,
                    gid === nothing ? missing : gid,
                ],
            )
            LibPQ.execute(
                conn,
                "DELETE FROM league_catalogues WHERE game_slug = \$1 AND year = \$2 AND league_id = \$3",
                [game_slug, Int(year), league_id],
            )
            sql = """
            INSERT INTO league_catalogues (game_slug, year, league_id, race_number, race_name, deadline, category, distance)
            VALUES (\$1, \$2, \$3, \$4, \$5, \$6, \$7, \$8)
            ON CONFLICT (game_slug, year, league_id, race_number) DO UPDATE SET
                race_name = EXCLUDED.race_name, deadline = EXCLUDED.deadline,
                category = EXCLUDED.category, distance = EXCLUDED.distance, updated_at = now()
            """
            for r in eachrow(df)
                LibPQ.execute(
                    conn,
                    sql,
                    [
                        game_slug,
                        Int(year),
                        league_id,
                        _sql_int(r.race_number),
                        _sql_str(r.race_name),
                        _sql_str(_row_get(r, :deadline, "")),
                        _sql_str(_row_get(r, :category, "")),
                        _sql_str(_row_get(r, :distance, "")),
                    ],
                )
            end

        elseif dt == "league/rosters"
            game_slug, league_id = _split_league_key(key)
            # Ensure parent league_teams exist before upserting rosters.
            seen_users = Set{String}()
            for r in eachrow(df)
                u = _sql_str(r.username)
                u in seen_users && continue
                push!(seen_users, u)
                tid = _sql_str(_row_get(r, :teamid, ""))
                isempty(strip(tid)) && (tid = u)
                LibPQ.execute(
                    conn,
                    """
                    INSERT INTO league_teams (game_slug, year, league_id, username, teamid, teamname)
                    VALUES (\$1, \$2, \$3, \$4, \$5, \$6)
                    ON CONFLICT (game_slug, year, league_id, username) DO UPDATE SET
                        teamid = EXCLUDED.teamid, teamname = EXCLUDED.teamname, updated_at = now()
                    """,
                    [game_slug, Int(year), league_id, u, tid, _sql_str(r.teamname)],
                )
            end
            LibPQ.execute(
                conn,
                "DELETE FROM league_rosters WHERE game_slug = \$1 AND year = \$2 AND league_id = \$3",
                [game_slug, Int(year), league_id],
            )
            sql = """
            INSERT INTO league_rosters (
                game_slug, year, league_id, username, race_number, rider,
                teamid, teamname, race_name, race_score, rider_cost, rider_score, status
            )
            VALUES (\$1, \$2, \$3, \$4, \$5, \$6, \$7, \$8, \$9, \$10, \$11, \$12, \$13)
            ON CONFLICT (game_slug, year, league_id, username, race_number, rider) DO UPDATE SET
                teamid = EXCLUDED.teamid, teamname = EXCLUDED.teamname, race_name = EXCLUDED.race_name,
                race_score = EXCLUDED.race_score, rider_cost = EXCLUDED.rider_cost,
                rider_score = EXCLUDED.rider_score, status = EXCLUDED.status, updated_at = now()
            """
            for r in eachrow(df)
                LibPQ.execute(
                    conn,
                    sql,
                    [
                        game_slug,
                        Int(year),
                        league_id,
                        _sql_str(r.username),
                        _sql_int(r.race_number),
                        _sql_str(r.rider),
                        _sql_str(_row_get(r, :teamid, "")),
                        _sql_str(r.teamname),
                        _sql_str(r.race_name),
                        _sql_int(r.race_score),
                        _sql_int(_row_get(r, :cost)),
                        _sql_int(_row_get(r, :score)),
                        String(status),
                    ],
                )
            end

        else
            error("db_save_snapshot: unhandled data type $(repr(dt))")
        end

        return run_id
    end
end

function _upsert_league_winner_rows!(
    conn::LibPQ.Connection,
    df::DataFrame,
    game_slug::AbstractString,
    year::Int,
    league_id::AbstractString,
    run_id::Int64,
)
    sql = """
    INSERT INTO league_winners (
        game_slug, year, league_id, pcs_slug, race_number,
        race_name, username, teamname, score, snapshot_date, run_id
    )
    VALUES (\$1, \$2, \$3, \$4, \$5, \$6, \$7, \$8, \$9, \$10::date, \$11)
    ON CONFLICT (game_slug, year, league_id, pcs_slug) DO UPDATE SET
        race_number = EXCLUDED.race_number,
        race_name = EXCLUDED.race_name,
        username = EXCLUDED.username,
        teamname = EXCLUDED.teamname,
        score = EXCLUDED.score,
        snapshot_date = EXCLUDED.snapshot_date,
        settled_at = now(),
        run_id = EXCLUDED.run_id
    """
    for r in eachrow(df)
        sdate = _sql_opt_str(_row_get(r, :snapshot_date))
        LibPQ.execute(
            conn,
            sql,
            [
                String(game_slug),
                Int(year),
                String(league_id),
                _sql_str(r.pcs_slug),
                coalesce(_sql_int(_row_get(r, :race_number, 0)), 0),
                _sql_str(_row_get(r, :race_name, "")),
                _sql_str(_row_get(r, :username, "")),
                _sql_str(r.teamname),
                _sql_int(r.score),
                sdate,
                run_id,
            ],
        )
    end
    return nothing
end

# ---------------------------------------------------------------------------
# League helpers on PostgreSQL
# ---------------------------------------------------------------------------

function db_archived_leagues()
    df = DataFrame(
        LibPQ.execute(
            get_db_connection(),
            """
            SELECT game_slug, year, league_id FROM leagues
            UNION
            SELECT DISTINCT game_slug, year, league_id FROM league_snapshots
            ORDER BY 1, 2, 3
            """,
        ),
    )
    return [
        (
            game_slug = String(r.game_slug),
            year = Int(r.year),
            league_id = String(r.league_id),
        ) for r in eachrow(df)
    ]
end

function db_league_snapshot_dates(
    game_slug::AbstractString,
    year::Integer,
    league_id::AbstractString,
)::Vector{Date}
    df = DataFrame(
        LibPQ.execute(
            get_db_connection(),
            """
            SELECT snapshot_date
            FROM league_snapshots
            WHERE game_slug = \$1 AND year = \$2 AND league_id = \$3
            ORDER BY snapshot_date ASC
            """,
            [String(game_slug), Int(year), String(league_id)],
        ),
    )
    nrow(df) == 0 && return Date[]
    return Date[Date(d) for d in df[!, :snapshot_date]]
end

function db_load_league_snapshot(
    game_slug::AbstractString,
    year::Integer,
    league_id::AbstractString;
    date::Union{Date,Nothing} = nothing,
)
    conn = get_db_connection()
    df = if date === nothing
        DataFrame(
            LibPQ.execute(
                conn,
                """
                SELECT payload::text AS payload
                FROM league_snapshots
                WHERE game_slug = \$1 AND year = \$2 AND league_id = \$3
                ORDER BY snapshot_date DESC
                LIMIT 1
                """,
                [String(game_slug), Int(year), String(league_id)],
            ),
        )
    else
        DataFrame(
            LibPQ.execute(
                conn,
                """
                SELECT payload::text AS payload
                FROM league_snapshots
                WHERE game_slug = \$1 AND year = \$2 AND league_id = \$3 AND snapshot_date = \$4::date
                LIMIT 1
                """,
                [String(game_slug), Int(year), String(league_id), string(date)],
            ),
        )
    end
    nrow(df) == 0 && return nothing
    return JSON3.read(String(df[1, :payload]))
end

function db_save_league_snapshot(
    json_text::AbstractString,
    game_slug::AbstractString,
    year::Integer,
    league_id::AbstractString;
    date::Date = Dates.today(),
    dry_run::Bool = false,
)
    sha = bytes2hex(sha256(json_text))
    conn = get_db_connection()
    latest = DataFrame(
        LibPQ.execute(
            conn,
            """
            SELECT sha256
            FROM league_snapshots
            WHERE game_slug = \$1 AND year = \$2 AND league_id = \$3
            ORDER BY snapshot_date DESC
            LIMIT 1
            """,
            [String(game_slug), Int(year), String(league_id)],
        ),
    )
    if nrow(latest) > 0 && String(latest[1, :sha256]) == sha
        return nothing
    end
    dry_run && return date
    db_transaction(conn) do c
        snap = JSON3.read(json_text)
        series_type = String(get(snap.meta, :series_type, "classics"))
        gid = get(snap.meta, :game_id, nothing)
        LibPQ.execute(
            c,
            """
            INSERT INTO leagues (game_slug, year, league_id, series_type, game_id)
            VALUES (\$1, \$2, \$3, \$4, \$5)
            ON CONFLICT (game_slug, year, league_id) DO NOTHING
            """,
            [String(game_slug), Int(year), String(league_id), series_type, _sql_int(gid)],
        )
        run_id =
            _insert_snapshot_run(c, "league/raw", "$(game_slug)_$(league_id)", Int(year), 1)
        LibPQ.execute(
            c,
            """
            INSERT INTO league_snapshots (game_slug, year, league_id, snapshot_date, sha256, payload, run_id)
            VALUES (\$1, \$2, \$3, \$4::date, \$5, \$6::jsonb, \$7)
            ON CONFLICT (game_slug, year, league_id, snapshot_date) DO UPDATE SET
                sha256 = EXCLUDED.sha256,
                payload = EXCLUDED.payload,
                run_id = EXCLUDED.run_id
            """,
            [
                String(game_slug),
                Int(year),
                String(league_id),
                string(date),
                sha,
                String(json_text),
                run_id,
            ],
        )
    end
    return date
end

function db_load_league_winners()
    df = DataFrame(
        LibPQ.execute(
            get_db_connection(),
            """
            SELECT pcs_slug, year, teamname, score
            FROM league_winners
            ORDER BY pcs_slug, year
            """,
        ),
    )
    out = NamedTuple[]
    for r in eachrow(df)
        push!(
            out,
            (
                pcs_slug = String(r.pcs_slug),
                year = Int(r.year),
                name = String(r.teamname),
                score = Int(r.score),
            ),
        )
    end
    counts = Dict{Tuple{String,Int},Int}()
    for w in out
        counts[(w.pcs_slug, w.year)] = get(counts, (w.pcs_slug, w.year), 0) + 1
    end
    dupes = sort([k for (k, n) in counts if n > 1])
    isempty(dupes) ||
        @warn "league_winners records more than one winner for $(length(dupes)) race-year(s); readers that key on (pcs_slug, year) will keep an arbitrary one" dupes
    return sort!(out; by = w -> (w.pcs_slug, w.year))
end

function db_append_league_winners(
    df::DataFrame,
    game_slug::AbstractString,
    year::Integer,
    league_id::AbstractString,
)
    isempty(df) && return nothing
    db_transaction() do conn
        run_id = _insert_snapshot_run(
            conn,
            "league/winners",
            "$(game_slug)_$(league_id)",
            Int(year),
            ARCHIVE_TYPES["league/winners"].version,
        )
        _upsert_league_winner_rows!(conn, df, game_slug, Int(year), league_id, run_id)
    end
    return nothing
end

function db_remove_league_winner(
    pcs_slug::AbstractString,
    game_slug::AbstractString,
    year::Integer,
    league_id::AbstractString,
)::Int
    conn = get_db_connection()
    hit = DataFrame(
        LibPQ.execute(
            conn,
            """
            SELECT username, snapshot_date
            FROM league_winners
            WHERE game_slug = \$1 AND year = \$2 AND league_id = \$3 AND pcs_slug = \$4
            """,
            [String(game_slug), Int(year), String(league_id), String(pcs_slug)],
        ),
    )
    nrow(hit) == 0 && return 0
    if any(
        r ->
            ismissing(r.snapshot_date) ||
            (isempty(String(r.username)) && ismissing(r.snapshot_date)),
        eachrow(hit),
    )
        error(
            "remove_league_winner: $pcs_slug $year in $game_slug/$league_id is a seeded row " *
            "(no snapshot_date). It was carried across when the league moved into the archive " *
            "and no raw snapshot can re-derive it, so removing it would destroy the " *
            "only record. Edit the winners table by hand if that is really what you want.",
        )
    end
    res = LibPQ.execute(
        conn,
        """
        DELETE FROM league_winners
        WHERE game_slug = \$1 AND year = \$2 AND league_id = \$3 AND pcs_slug = \$4
        """,
        [String(game_slug), Int(year), String(league_id), String(pcs_slug)],
    )
    return LibPQ.num_affected_rows(res)
end

"""
Load league metadata, catalogue, and final rosters directly from Postgres
(`leagues`, `league_catalogues`, `league_rosters`) for winner derivation when
a 2027 league has no `league_snapshots` rows.
"""
function db_league_current_state(
    game_slug::AbstractString,
    year::Integer,
    league_id::AbstractString,
)
    conn = get_db_connection()
    ldf = DataFrame(
        LibPQ.execute(
            conn,
            """
            SELECT series_type, updated_at
            FROM leagues
            WHERE game_slug = \$1 AND year = \$2 AND league_id = \$3
            """,
            [String(game_slug), Int(year), String(league_id)],
        ),
    )
    nrow(ldf) == 0 && return nothing
    series_type = String(ldf[1, :series_type])

    cat_df = DataFrame(
        LibPQ.execute(
            conn,
            """
            SELECT race_number, race_name, deadline
            FROM league_catalogues
            WHERE game_slug = \$1 AND year = \$2 AND league_id = \$3
            ORDER BY race_number
            """,
            [String(game_slug), Int(year), String(league_id)],
        ),
    )

    standings_df = DataFrame(
        LibPQ.execute(
            conn,
            """
            SELECT username, teamname, race_name, race_number,
                   MAX(race_score) AS score,
                   MAX(updated_at) AT TIME ZONE 'UTC' AS latest_updated
            FROM league_rosters
            WHERE game_slug = \$1 AND year = \$2 AND league_id = \$3 AND status = 'final'
            GROUP BY username, teamname, race_name, race_number
            ORDER BY race_number, username
            """,
            [String(game_slug), Int(year), String(league_id)],
        ),
    )

    standings = if nrow(standings_df) == 0
        DataFrame(
            username = String[],
            teamname = String[],
            race_name = String[],
            race_number = Int[],
            score = Float64[],
        )
    else
        DataFrame(
            username = _col_str(standings_df[!, :username]),
            teamname = _col_str(standings_df[!, :teamname]),
            race_name = _col_str(standings_df[!, :race_name]),
            race_number = _col_int(standings_df[!, :race_number]),
            score = _col_float(standings_df[!, :score]),
        )
    end

    latest_ts =
        if nrow(standings_df) > 0 && !all(ismissing, standings_df[!, :latest_updated])
            maximum(DateTime(x) for x in standings_df[!, :latest_updated] if !ismissing(x))
        else
            DateTime(Dates.today())
        end

    deadlines = Dict{Int,DateTime}()
    catalogue_nums = Set{Int}()
    for r in eachrow(cat_df)
        rn = Int(r.race_number)
        push!(catalogue_nums, rn)
        dl = _sql_str(r.deadline, "")
        if !isempty(dl)
            try
                deadlines[rn] = DateTime(dl, "yyyy-mm-dd HH:MM:SS")
            catch
            end
        end
    end

    return (; series_type, standings, deadlines, catalogue_nums, latest_ts)
end

# ---------------------------------------------------------------------------
# Bulk queries for hot paths (breakaway observations, archive audit)
# ---------------------------------------------------------------------------

"""
    db_pcs_results_breakaways() -> DataFrame

Fetch all one-day breakaway columns from `pcs_results` in a single query.
"""
function db_pcs_results_breakaways()::DataFrame
    df = DataFrame(
        LibPQ.execute(
            get_db_connection(),
            """
            SELECT pcs_slug, year, riderkey, in_breakaway, breakaway_km
            FROM pcs_results
            ORDER BY pcs_slug, year, riderkey
            """,
        ),
    )
    nrow(df) == 0 && return DataFrame(
        pcs_slug = String[],
        year = Int[],
        riderkey = String[],
        in_breakaway = Bool[],
        breakaway_km = Union{Float64,Missing}[],
    )
    return DataFrame(
        pcs_slug = _col_str(df[!, :pcs_slug]),
        year = _col_int(df[!, :year]),
        riderkey = _col_str(df[!, :riderkey]),
        in_breakaway = _col_bool(df[!, :in_breakaway]),
        breakaway_km = _col_opt_float(df[!, :breakaway_km]; keep_union = true),
    )
end

"""
    db_sync_race_catalogue() -> String

Upsert `CLASSICS_RACES_2026`, `_STAGE_RACE_VG_SLUGS`/`GRAND_TOUR_RACES`, and
`VG_CLASSICS_SLUGS` into PostgreSQL `races` and `season_game_slugs`.
"""
function db_sync_race_catalogue()::String
    db_transaction() do conn
        valid_years = [Int(from_year) for (from_year, _) in VG_CLASSICS_SLUGS]
        for (from_year, slug) in VG_CLASSICS_SLUGS
            LibPQ.execute(
                conn,
                """
                INSERT INTO season_game_slugs (series_type, from_year, game_slug)
                VALUES ('classics', \$1, \$2)
                ON CONFLICT (series_type, from_year) DO UPDATE SET game_slug = EXCLUDED.game_slug
                """,
                [Int(from_year), String(slug)],
            )
        end
        LibPQ.execute(
            conn,
            "DELETE FROM season_game_slugs WHERE series_type = 'classics' AND NOT (from_year = ANY(\$1))",
            [valid_years],
        )
        valid_slugs = String[]
        race_sql = """
        INSERT INTO races (pcs_slug, name, squash, format, category, race_date, vg_game_slug, n_stages, month)
        VALUES (\$1, \$2, \$3, \$4, \$5, \$6, \$7, \$8, \$9)
        ON CONFLICT (pcs_slug) DO UPDATE SET
            name = EXCLUDED.name, squash = EXCLUDED.squash, format = EXCLUDED.format,
            category = EXCLUDED.category, race_date = EXCLUDED.race_date,
            vg_game_slug = EXCLUDED.vg_game_slug, n_stages = EXCLUDED.n_stages,
            month = EXCLUDED.month
        """
        for r in CLASSICS_RACES_2026
            push!(valid_slugs, r.pcs_slug)
            LibPQ.execute(
                conn,
                race_sql,
                [
                    r.pcs_slug,
                    r.name,
                    race_squash(r.name),
                    "oneday",
                    Int(r.category),
                    r.date,
                    missing,
                    missing,
                    missing,
                ],
            )
        end
        for slug in sort(collect(keys(_STAGE_RACE_VG_SLUGS)))
            push!(valid_slugs, slug)
            gt_idx = findfirst(gt -> gt.pcs_slug == slug, GRAND_TOUR_RACES)
            gt = gt_idx === nothing ? nothing : GRAND_TOUR_RACES[gt_idx]
            name = gt === nothing ? titlecase(replace(slug, "-" => " ")) : gt.name
            LibPQ.execute(
                conn,
                race_sql,
                [
                    slug,
                    name,
                    race_squash(name),
                    "stage",
                    missing,
                    missing,
                    _STAGE_RACE_VG_SLUGS[slug],
                    Int(grand_tour_stages(slug)),
                    gt === nothing ? missing : Int(gt.month),
                ],
            )
        end
        LibPQ.execute(
            conn,
            "DELETE FROM races WHERE NOT (pcs_slug = ANY(\$1))",
            [valid_slugs],
        )
    end
    return "postgres:races+season_game_slugs"
end

function db_race_catalogue_matches()::Bool
    conn = get_db_connection()
    slugs_df = DataFrame(
        LibPQ.execute(
            conn,
            "SELECT from_year, game_slug FROM season_game_slugs WHERE series_type = 'classics' ORDER BY from_year",
        ),
    )
    db_slugs = [(Int(r.from_year), String(r.game_slug)) for r in eachrow(slugs_df)]
    db_slugs == VG_CLASSICS_SLUGS || return false

    races_df = DataFrame(
        LibPQ.execute(
            conn,
            "SELECT pcs_slug, name, squash, format, category, race_date, vg_game_slug, n_stages, month FROM races ORDER BY pcs_slug",
        ),
    )
    expected = Dict{String,NamedTuple}()
    for r in CLASSICS_RACES_2026
        expected[r.pcs_slug] = (
            name = r.name,
            squash = race_squash(r.name),
            format = "oneday",
            category = Int(r.category),
            race_date = r.date,
            vg_game_slug = missing,
            n_stages = missing,
            month = missing,
        )
    end
    for slug in keys(_STAGE_RACE_VG_SLUGS)
        gt_idx = findfirst(gt -> gt.pcs_slug == slug, GRAND_TOUR_RACES)
        gt = gt_idx === nothing ? nothing : GRAND_TOUR_RACES[gt_idx]
        name = gt === nothing ? titlecase(replace(slug, "-" => " ")) : gt.name
        expected[slug] = (
            name = name,
            squash = race_squash(name),
            format = "stage",
            category = missing,
            race_date = missing,
            vg_game_slug = _STAGE_RACE_VG_SLUGS[slug],
            n_stages = Int(grand_tour_stages(slug)),
            month = gt === nothing ? missing : Int(gt.month),
        )
    end
    nrow(races_df) == length(expected) || return false
    for r in eachrow(races_df)
        slug = String(r.pcs_slug)
        haskey(expected, slug) || return false
        e = expected[slug]
        isequal(String(r.name), e.name) || return false
        isequal(String(r.squash), e.squash) || return false
        isequal(String(r.format), e.format) || return false
        isequal(ismissing(r.category) ? missing : Int(r.category), e.category) ||
            return false
        isequal(ismissing(r.race_date) ? missing : String(r.race_date), e.race_date) ||
            return false
        isequal(
            ismissing(r.vg_game_slug) ? missing : String(r.vg_game_slug),
            e.vg_game_slug,
        ) || return false
        isequal(ismissing(r.n_stages) ? missing : Int(r.n_stages), e.n_stages) ||
            return false
        isequal(ismissing(r.month) ? missing : Int(r.month), e.month) || return false
    end
    return true
end

function db_audit_archive()
    conn = get_db_connection()
    counts = NamedTuple{(:data_type, :races, :files, :rows),Tuple{String,Int,Int,Int}}[]
    for dt in sort(collect(keys(_DB_SNAPSHOT_SPECS)))
        spec = _DB_SNAPSHOT_SPECS[dt]
        where = isempty(spec.extra_where) ? "" : " WHERE $(spec.extra_where)"
        prefix = occursin(" c JOIN ", spec.table) ? "c." : ""
        key_expr =
            spec.key_mode === :league_key ?
            "($(prefix)game_slug || '_' || $(prefix)league_id)" : String(spec.key_mode)
        sql = """
        SELECT COUNT(DISTINCT $key_expr) AS n_keys,
               COUNT(DISTINCT ($key_expr, $(spec.year_col))) AS n_snaps,
               COUNT(*) AS n_rows
        FROM $(spec.table)$where
        """
        df = DataFrame(LibPQ.execute(conn, sql))
        n_rows = Int(df[1, :n_rows])
        n_rows == 0 && continue
        push!(
            counts,
            (
                data_type = dt,
                races = Int(df[1, :n_keys]),
                files = Int(df[1, :n_snaps]),
                rows = n_rows,
            ),
        )
    end
    return (
        unknown_types = String[],
        stray_files = String[],
        empty_races = String[],
        missing_columns = NamedTuple{(:path, :missing),Tuple{String,Vector{Symbol}}}[],
        missing_provenance = String[],
        unreadable = String[],
        counts = counts,
    )
end

# ---------------------------------------------------------------------------
# Odds paste/import workflow (immutable printed `rider`, `riderkey = createkey(rider)`)
# ---------------------------------------------------------------------------

"""
    import_odds(text, pcs_slug, year; market="winner", source_url="", archive_dir=archive_dir()) -> DataFrame

Parse pasted Oddschecker / bookmaker odds text and store it in the `odds`
table, preserving exact paste `row_order`, immutable printed `rider`, and
`riderkey = createkey(rider)`.

`market` must be one of `"winner"`, `"points"`, `"kom"`, `"stagewin"`.
"""
function import_odds(
    text::AbstractString,
    pcs_slug::AbstractString,
    year::Integer;
    market::AbstractString = "winner",
    source_url::AbstractString = "",
    archive_dir::String = archive_dir(),
)::DataFrame
    dt = get(_MARKET_TO_ODDS_TYPE, String(market), nothing)
    dt === nothing && error(
        "import_odds: invalid market $(repr(market)); expected one of $(sort(collect(keys(_MARKET_TO_ODDS_TYPE))))",
    )
    df = parse_oddschecker_odds(String(text))
    nrow(df) == 0 &&
        error("import_odds: no rider/odds pairs parsed for $pcs_slug $year ($market)")
    # Re-derive raw riderkey from immutable printed rider name.
    df[!, :rider] = String.(df.rider)
    df[!, :riderkey] = createkey.(df.rider)
    save_race_snapshot(
        df,
        dt,
        String(pcs_slug),
        Int(year);
        archive_dir = archive_dir,
        source_url = source_url,
    )
    return df
end

"""
    import_odds_file(path, pcs_slug, year; market="winner", archive_dir=archive_dir()) -> DataFrame

Read a bookmaker paste file and store it via `import_odds`.
"""
function import_odds_file(
    path::AbstractString,
    pcs_slug::AbstractString,
    year::Integer;
    market::AbstractString = "winner",
    archive_dir::String = archive_dir(),
)::DataFrame
    isfile(path) || error("import_odds_file: file not found at $path")
    return import_odds(
        read(path, String),
        pcs_slug,
        year;
        market = market,
        source_url = String(path),
        archive_dir = archive_dir,
    )
end

# ---------------------------------------------------------------------------
# Rider name matching overrides (migration 002)
# ---------------------------------------------------------------------------

"""
    db_load_rider_overrides() -> Vector{RiderOverride}

Load every reviewed rider override from PostgreSQL `rider_overrides`, in
insertion order, checking for duplicate scopes just like `parse_rider_overrides`.
"""
function db_load_rider_overrides()::Vector{RiderOverride}
    conn = get_db_connection()
    df = DataFrame(LibPQ.execute(
        conn,
        """
        SELECT kind, printed, rider, source, pcs_slug, year, reason, reviewed
        FROM rider_overrides
        ORDER BY override_id ASC
        """,
    ))
    entries = RiderOverride[]
    seen = Set{Any}()
    for row in eachrow(df)
        kind = Symbol(String(row.kind))
        printed = String(row.printed)
        rider = ismissing(row.rider) ? nothing : String(row.rider)
        source = ismissing(row.source) ? nothing : String(row.source)
        race = ismissing(row.pcs_slug) ? nothing : String(row.pcs_slug)
        year = ismissing(row.year) ? nothing : Int(row.year)
        reason = String(row.reason)
        reviewed = row.reviewed
        e = RiderOverride(kind, printed, rider, source, race, year, reason, reviewed)
        ident = (
            e.kind,
            createkey(e.printed),
            e.source,
            e.race,
            e.year,
            e.kind == :refuse && e.rider !== nothing ? createkey(e.rider) : nothing,
        )
        ident in seen && error(
            "rider overrides: duplicate entry $(repr(e.printed)) ($(e.kind)) in one scope",
        )
        push!(seen, ident)
        push!(entries, e)
    end
    return entries
end
