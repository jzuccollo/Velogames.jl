using DataFrames
using Velogames
using Test
using JuMP
using Dates
using Random
using Statistics
using TOML
using Gumbo
using Cascadia

include("test_utilities.jl")
include("test_cache_key.jl")
include("test_scoring.jl")
include("test_simulation.jl")
include("test_optimisation.jl")
include("test_scraping.jl")
include("test_stage_race.jl")
include("test_archival.jl")
include("test_postgres.jl")
include("test_backtesting.jl")
include("test_offline.jl")
