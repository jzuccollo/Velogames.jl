# PostgreSQL backend tests (read parity against vgleague + write tests strictly against vgleague_test).
#
# Guard: write tests refuse to run unless the target DB URL ends in `_test`
# (default: postgresql://vgleague_rw@localhost:5432/vgleague_test).

using LibPQ

const PG_TEST_DB_URL = get(
    ENV,
    "VGLEAGUE_TEST_DB_URL",
    "postgresql://vgleague_rw@localhost:5432/vgleague_test",
)

function _pg_available(url::String)
    try
        conn = LibPQ.Connection(url)
        close(conn)
        return true
    catch
        return false
    end
end

@testset "PostgreSQL backend (vgleague_test writes + type parity)" begin
    if !_pg_available(PG_TEST_DB_URL)
        @warn "Skipping PostgreSQL tests: cannot connect to $PG_TEST_DB_URL"
    else
        @assert endswith(PG_TEST_DB_URL, "_test") "Refusing to run write tests against non-test DB: $PG_TEST_DB_URL"

        test_slug = "__pg_test_race__"
        test_year = 2099
        test_league_slug = "__pg_test_classics__"
        test_league_id = "999999999"
        test_run_id = "20990101T000000-test"

        function _cleanup_test_rows()
            with_db_url(PG_TEST_DB_URL) do
                conn = Velogames.get_db_connection()
                for tbl in (
                    "pcs_results",
                    "pcs_stage_results",
                    "pcs_gc_results",
                    "pcs_abandons",
                    "pcs_stage_profiles",
                    "pcs_specialty",
                    "odds",
                    "oracle",
                    "predictions",
                )
                    LibPQ.execute(
                        conn,
                        "DELETE FROM $tbl WHERE pcs_slug = \$1 AND year = \$2",
                        [test_slug, test_year],
                    )
                end
                LibPQ.execute(
                    conn,
                    "DELETE FROM leagues WHERE game_slug = \$1 AND year = \$2 AND league_id = \$3",
                    [test_league_slug, test_year, test_league_id],
                )
                LibPQ.execute(
                    conn,
                    "DELETE FROM fetch_runs WHERE entity_key = \$1 OR entity_key = \$2 OR external_run_id = \$3",
                    [test_slug, "$(test_league_slug)_$(test_league_id)", test_run_id],
                )
            end
        end

        _cleanup_test_rows()
        try
            with_db_url(PG_TEST_DB_URL) do
                @test use_postgres()
                @test storage_backend() === :postgres

                @testset "Race catalogue matches Postgres" begin
                    @test race_catalogue_matches()
                end

                @testset "PCS ingestion upserts and nullable column semantics" begin
                    # 1. pcs_results: breakaway_km preserves missing vs Float64
                    pcs_res = DataFrame(
                        position = [1, 2, 999],
                        rider = [
                            "Tadej Pogačar",
                            "Mathieu van der Poel",
                            "Unattached Rider",
                        ],
                        team = ["UAE Team Emirates", "Alpecin-Deceuninck", ""],
                        riderkey = createkey.([
                            "Tadej Pogačar",
                            "Mathieu van der Poel",
                            "Unattached Rider",
                        ]),
                        in_breakaway = [true, false, false],
                        breakaway_km = Union{Float64,Missing}[42.5, missing, missing],
                    )
                    save_race_snapshot(
                        pcs_res,
                        "pcs_results",
                        test_slug,
                        test_year;
                        source_url = "https://www.procyclingstats.com/race/$test_slug/$test_year/result",
                    )
                    loaded = load_race_snapshot("pcs_results", test_slug, test_year)
                    @test loaded !== nothing
                    @test nrow(loaded) == 3
                    @test eltype(loaded.position) == Int
                    @test eltype(loaded.in_breakaway) == Bool
                    @test eltype(loaded.breakaway_km) == Union{Missing,Float64}
                    @test loaded.breakaway_km[1] == 42.5
                    @test ismissing(loaded.breakaway_km[2])
                    @test loaded.team[3] == ""

                    # Idempotent re-upsert
                    save_race_snapshot(pcs_res, "pcs_results", test_slug, test_year)
                    @test nrow(load_race_snapshot("pcs_results", test_slug, test_year)) == 3

                    # Provenance recorded in fetch_runs
                    prov = archive_provenance("pcs_results", test_slug, test_year)
                    @test prov !== nothing
                    @test prov["data_type"] == "pcs_results"
                    @test !isempty(prov["fetched_at"])

                    # 2. pcs_specialty: hills nullable vs absent
                    spec_no_hills = DataFrame(
                        rider = ["Tadej Pogačar", "Unfetched Rider"],
                        riderkey = createkey.(["Tadej Pogačar", "Unfetched Rider"]),
                        oneday = Union{Int,Missing}[4500, missing],
                        gc = Union{Int,Missing}[5000, missing],
                        tt = Union{Int,Missing}[1200, missing],
                        sprint = Union{Int,Missing}[800, missing],
                        climber = Union{Int,Missing}[4900, missing],
                    )
                    save_race_snapshot(spec_no_hills, "pcs_specialty", test_slug, test_year)
                    s1 = load_race_snapshot("pcs_specialty", test_slug, test_year)
                    @test s1 !== nothing
                    @test !(:hills in propertynames(s1))
                    @test eltype(s1.oneday) == Union{Missing,Int}
                    @test count(ismissing, s1.oneday) == 1

                    spec_with_hills = copy(spec_no_hills)
                    spec_with_hills[!, :hills] = Union{Int,Missing}[2100, missing]
                    save_race_snapshot(
                        spec_with_hills,
                        "pcs_specialty",
                        test_slug,
                        test_year,
                    )
                    s2 = load_race_snapshot("pcs_specialty", test_slug, test_year)
                    @test :hills in propertynames(s2)
                    @test eltype(s2.hills) == Union{Missing,Int}
                    @test count(ismissing, s2.hills) == 1
                    @test first(skipmissing(s2.hills)) == 2100

                    # 3. pcs_stage_results, pcs_gc_results, pcs_abandons, pcs_stage_profiles
                    st_res = DataFrame(
                        riderkey = createkey.(["Tadej Pogačar", "Jonas Vingegaard"]),
                        rider = ["Tadej Pogačar", "Jonas Vingegaard"],
                        team = ["UAE", "Visma"],
                        position = [1, 2],
                        stage = [1, 1],
                    )
                    save_race_snapshot(st_res, "pcs_stage_results", test_slug, test_year)
                    @test nrow(
                        load_race_snapshot("pcs_stage_results", test_slug, test_year),
                    ) == 2

                    gc_res = DataFrame(
                        position = [1, 2],
                        rider = ["Tadej Pogačar", "Jonas Vingegaard"],
                        team = ["UAE", "Visma"],
                        riderkey = createkey.(["Tadej Pogačar", "Jonas Vingegaard"]),
                    )
                    save_race_snapshot(gc_res, "pcs_gc_results", test_slug, test_year)
                    @test nrow(
                        load_race_snapshot("pcs_gc_results", test_slug, test_year),
                    ) == 2

                    ab_df = DataFrame(
                        riderkey = [createkey("Dropped Rider")],
                        rider = ["Dropped Rider"],
                        abandon_stage = [5],
                    )
                    save_race_snapshot(ab_df, "pcs_abandons", test_slug, test_year)
                    ab_loaded = load_race_snapshot("pcs_abandons", test_slug, test_year)
                    @test nrow(ab_loaded) == 1
                    @test eltype(ab_loaded.abandon_stage) == Int

                    profs = [flat_stage(1), mountain_stage(2)]
                    save_race_snapshot(
                        stage_profiles_frame(profs),
                        "pcs_stage_profiles",
                        test_slug,
                        test_year,
                    )
                    loaded_profs = load_stage_profiles(test_slug, test_year)
                    @test length(loaded_profs) == 2
                    @test loaded_profs[1].stage_type == :flat
                    @test loaded_profs[2].is_summit_finish == true
                end

                @testset "Odds import preserves row_order, printed rider, and raw riderkey" begin
                    paste = """
                    Tadej Pogacar
                    2/1\t9/4\t5/2
                    Mathieu van der Poel
                    4/1\t9/2\t5/1
                    Tadej Pogacar
                    3/1\t7/2\t4/1
                    """
                    imported = import_odds(paste, test_slug, test_year; market = "winner")
                    @test nrow(imported) == 3
                    loaded = load_race_snapshot("odds", test_slug, test_year)
                    @test loaded !== nothing
                    @test nrow(loaded) == 3
                    # Exact paste order preserved, including duplicate spelling
                    @test loaded.rider ==
                          ["Tadej Pogacar", "Mathieu van der Poel", "Tadej Pogacar"]
                    @test loaded.riderkey == createkey.(loaded.rider)
                    @test loaded.odds[1] < loaded.odds[3]
                end

                @testset "Predictions stage=0 JSONB metadata and stage>=1 per-stage rows" begin
                    pred0 = DataFrame(
                        riderkey = createkey.(["Tadej Pogačar", "Jonas Vingegaard"]),
                        rider = ["Tadej Pogačar", "Jonas Vingegaard"],
                        team = ["UAE", "Visma"],
                        cost = [28, 26],
                        strength = [3.5, 3.2],
                        uncertainty = [0.4, 0.45],
                        expected_vg_points = [1800.0, 1650.0],
                        selection_frequency = [0.95, 0.85],
                        chosen = [true, true],
                        shift_pcs = [1.2, 1.1],
                        info_share_odds = [0.55, 0.50],
                        strength_mountain = [3.8, 3.7],
                    )
                    save_predictions(
                        pred0,
                        test_slug,
                        test_year;
                        stage = 0,
                        model_version = "v2",
                    )
                    l0 = load_race_snapshot("predictions", test_slug, test_year)
                    @test l0 !== nothing
                    @test nrow(l0) == 2
                    @test :shift_pcs in propertynames(l0)
                    @test :info_share_odds in propertynames(l0)
                    @test :strength_mountain in propertynames(l0)
                    @test eltype(l0.chosen) == Bool
                    @test l0.shift_pcs[findfirst(==("Tadej Pogačar"), l0.rider)] == 1.2

                    # 2027 per-stage row (stage >= 1)
                    pred1 = DataFrame(
                        riderkey = createkey.(["Tadej Pogačar", "Jonas Vingegaard"]),
                        rider = ["Tadej Pogačar", "Jonas Vingegaard"],
                        team = ["UAE", "Visma"],
                        cost = [28, 26],
                        strength = [2.9, 2.7],
                        win_prob = [0.35, 0.25],
                        stage_type = ["mountain", "mountain"],
                        podium_prob = [0.70, 0.60],
                        top10_prob = [0.95, 0.90],
                    )
                    save_predictions(
                        pred1,
                        test_slug,
                        test_year;
                        stage = 1,
                        model_version = "v2",
                    )
                    l1 = load_predictions(test_slug, test_year; stage = 1)
                    @test l1 !== nothing
                    @test nrow(l1) == 2
                    @test l1.stage_type == ["mountain", "mountain"]
                    @test l1.win_prob[findfirst(==("Tadej Pogačar"), l1.rider)] ≈ 0.35
                    # stage=0 unaffected by stage=1 write
                    @test nrow(load_race_snapshot("predictions", test_slug, test_year)) == 2
                end

                @testset "Run log round-trip in fetch_runs" begin
                    rec = RunRecord(
                        test_run_id,
                        "test-phase",
                        DateTime(2099, 1, 15, 12, 0, 0),
                        DateTime(2099, 1, 15, 12, 1, 0),
                        "ok",
                        gethostname(),
                        [test_slug],
                        "pg test run",
                    )
                    path = write_run_record(rec)
                    @test startswith(path, "postgres:fetch_runs:")
                    log_df = read_run_log(; months = [Date(2099, 1, 1)])
                    hit = filter(:run_id => ==(test_run_id), log_df)
                    @test nrow(hit) == 1
                    @test hit.detail[1] == "pg test run"
                end

                @testset "League winners seeded-row guard and 2027 league_rosters derivation" begin
                    conn = Velogames.get_db_connection()
                    # Seed a synthetic classics league with rosters + catalogue (no league_snapshots)
                    LibPQ.execute(
                        conn,
                        "INSERT INTO leagues (game_slug, year, league_id, series_type, game_id) VALUES (\$1, \$2, \$3, 'classics', 13)",
                        [test_league_slug, test_year, test_league_id],
                    )
                    LibPQ.execute(
                        conn,
                        """
                        INSERT INTO league_catalogues (game_slug, year, league_id, race_number, race_name, deadline, category, distance)
                        VALUES (\$1, \$2, \$3, 1, 'Omloop Nieuwsblad', '2099-02-28 11:00:00', '2', '200km')
                        """,
                        [test_league_slug, test_year, test_league_id],
                    )
                    LibPQ.execute(
                        conn,
                        """
                        INSERT INTO league_teams (game_slug, year, league_id, username, teamid, teamname, vgpoints)
                        VALUES (\$1, \$2, \$3, 'alice', 't1', 'Alice Team', 500),
                               (\$1, \$2, \$3, 'bob', 't2', 'Bob Team', 750)
                        """,
                        [test_league_slug, test_year, test_league_id],
                    )
                    LibPQ.execute(
                        conn,
                        """
                        INSERT INTO league_rosters (game_slug, year, league_id, username, race_number, rider, teamid, teamname, race_name, race_score, rider_cost, rider_score, status)
                        VALUES (\$1, \$2, \$3, 'alice', 1, 'Rider A', 't1', 'Alice Team', 'Omloop Nieuwsblad', 500, 12, 500, 'final'),
                               (\$1, \$2, \$3, 'bob',   1, 'Rider B', 't2', 'Bob Team',   'Omloop Nieuwsblad', 750, 14, 750, 'final')
                        """,
                        [test_league_slug, test_year, test_league_id],
                    )

                    # Before 24-hour hold: nothing derived
                    early = derive_league_winners(
                        test_league_slug,
                        test_year,
                        test_league_id;
                        min_age_hours = 24,
                        now = DateTime(2099, 2, 28, 20, 0, 0),
                    )
                    @test isempty(early)

                    # After 24-hour hold: Bob wins
                    settled = derive_league_winners(
                        test_league_slug,
                        test_year,
                        test_league_id;
                        min_age_hours = 24,
                        now = DateTime(2099, 3, 2, 12, 0, 0),
                    )
                    @test nrow(settled) == 1
                    @test settled.pcs_slug[1] == "omloop-het-nieuwsblad"
                    @test settled.username[1] == "bob"
                    @test settled.score[1] == 750.0

                    # Upsert into league_winners and verify removal (--redrive)
                    append_league_winners(
                        settled,
                        test_league_slug,
                        test_year,
                        test_league_id,
                    )
                    @test remove_league_winner(
                        "omloop-het-nieuwsblad",
                        test_league_slug,
                        test_year,
                        test_league_id,
                    ) == 1

                    # Seeded-row guard: username == "" and snapshot_date IS NULL must be refused
                    seeded = DataFrame(
                        pcs_slug = ["strade-bianche"],
                        year = [test_year],
                        race_number = [4],
                        username = [""],
                        teamname = ["Historic Winner"],
                        score = [900.0],
                        snapshot_date = [""],
                    )
                    append_league_winners(
                        seeded,
                        test_league_slug,
                        test_year,
                        test_league_id,
                    )
                    @test_throws ErrorException remove_league_winner(
                        "strade-bianche",
                        test_league_slug,
                        test_year,
                        test_league_id,
                    )
                end

                @testset "Rider overrides loaded from PostgreSQL match TOML" begin
                    pg_ov = Velogames.load_rider_overrides()
                    toml_ov = Velogames.load_rider_overrides(Velogames.RIDER_OVERRIDES_PATH)
                    @test length(pg_ov) == length(toml_ov)
                    @test length(pg_ov) >= 27
                    for (a, b) in zip(pg_ov, toml_ov)
                        @test a.kind == b.kind
                        @test a.printed == b.printed
                        @test a.rider == b.rider
                        @test a.source == b.source
                        @test a.race == b.race
                        @test a.year == b.year
                        @test a.reason == b.reason
                        @test Date(a.reviewed) == Date(b.reviewed)
                    end
                end
            end
        finally
            _cleanup_test_rows()
        end
    end
end
