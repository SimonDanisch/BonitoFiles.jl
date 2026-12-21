using Test

@testset "BonitoFiles" begin
    include("core.jl")
    include("thumbnails.jl")
    include("explorer.jl")
end
