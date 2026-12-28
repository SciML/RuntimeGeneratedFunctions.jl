using Test
using RuntimeGeneratedFunctions, BenchmarkTools
using Serialization

RuntimeGeneratedFunctions.init(@__MODULE__)

# Used by the tests that run a script in a fresh process.
proj = dirname(Base.active_project())
julia = joinpath(Sys.BINDIR, "julia")

function f(_du, _u, _p, _t)
    @inbounds _du[1] = _u[1]
    @inbounds _du[2] = _u[2]
    return nothing
end

ex1 = :(
    (_du, _u, _p, _t) -> begin
        @inbounds _du[1] = _u[1]
        @inbounds _du[2] = _u[2]
        nothing
    end
)

ex2 = :(
    function f(_du, _u, _p, _t)
        @inbounds _du[1] = _u[1]
        @inbounds _du[2] = _u[2]
        return nothing
    end
)

ex3 = :(
    function (_du::T, _u::Vector{E}, _p::P, _t::Any) where {T <: Vector, E, P}
        @inbounds _du[1] = _u[1]
        @inbounds _du[2] = _u[2]
        return nothing
    end
)

f0 = @RuntimeGeneratedFunction(:(() -> 42))
f1 = @RuntimeGeneratedFunction(ex1)
f2 = @RuntimeGeneratedFunction(ex2)
f3 = @RuntimeGeneratedFunction(ex3)

@test f0() === 42

@test f1 isa Function

@testset "Argument type and arity constraints" begin
    typed = @RuntimeGeneratedFunction(:((x::Int) -> 7))
    @test typed(41) === 7
    @test_throws MethodError typed(1.0)

    unary = @RuntimeGeneratedFunction(:(x -> x))
    @test_throws MethodError unary()
    @test_throws MethodError unary(1, 2)

    reassign = (x::Float32) -> (x = 1 / 3; x)
    rgf_reassign = @RuntimeGeneratedFunction(:((x::Float32) -> (x = 1 / 3; x)))
    @test rgf_reassign(1.0f0) === reassign(1.0f0)
    @test @RuntimeGeneratedFunction(:((::Int) -> 7))(41) === 7
    for ex in (
            :(
                function (x::Vector{T},) where {T}
                    T
                end
            ),
            :(
                function (x::Vector{T},) where {T <: Real}
                    T
                end
            ),
            :(
                function (x::Vector{T},) where {T, S}
                    T
                end
            ),
        )
        @test @RuntimeGeneratedFunction(ex)([1]) === Int
    end
    diagonal = @RuntimeGeneratedFunction(
        :(
            function (x::T, y::T) where {T}
                T
            end
        )
    )
    @test diagonal(1, 2) === Int
    @test_throws MethodError diagonal(1, 2.0)

    plain = @RuntimeGeneratedFunction(:(x -> x + 1))
    @test (@inferred plain(41)) === 42
    for f in (plain, typed)
        @test hasproperty(f, :body)
        @test f.body.head === :block
        @test drop_expr(f).body === nothing
    end
    @test @RuntimeGeneratedFunction(:(x -> $(plain.body)))(41) === 42
end

@testset "Other signature forms" begin
    arguments(x::Int, y::Int = x + 1; scale::Int = 2, extra...) =
        (scale * (x + y), (; extra...))
    rgf = @RuntimeGeneratedFunction(
        :(f(x::Int, y::Int = x + 1; scale::Int = 2, extra...) = (scale * (x + y), (; extra...)))
    )
    @test rgf(1) === arguments(1)
    @test rgf(1, 3; scale = 4, extra = 5) === arguments(1, 3; scale = 4, extra = 5)
    @test_throws TypeError rgf(1; scale = 1.0)
    @test_throws MethodError rgf(1.0)

    varargs = @RuntimeGeneratedFunction(:(f(x::Int, xs::Vararg{T, N}) where {T, N} = (N, T, xs)))
    @test varargs(1, 2, 3) === (2, Int, (2, 3))
    @test_throws MethodError varargs(1, 2, 3.0)
    @test @RuntimeGeneratedFunction(:(f(x::Int)::Float64 = return x))(2) === 2.0
    @test @RuntimeGeneratedFunction(:((Int::Int) -> Int))(2) === 2
    @test @RuntimeGeneratedFunction(:(f(x::Type{T}) where {T} = T))(Int) === Int
    @test @RuntimeGeneratedFunction(:(f(x::T, y = zero(T)) where {T} = (x, y)))(2) === (2, 0)
end

const FixedTail = Vararg{Int, 2}

@testset "Closure defaults and vararg bindings" begin
    native_positional(x, g = y -> y + x) = g(2)
    native_keywords(x; g = y -> y + x) = g(2)
    positional = @RuntimeGeneratedFunction(:(f(x, g = (y -> y + x)) = g(2)))
    keywords = @RuntimeGeneratedFunction(:(f(x; g = (y -> y + x)) = g(2)))
    @test positional(3) === native_positional(3) === 5
    @test keywords(3) === native_keywords(3) === 5
    @test positional(3, identity) === native_positional(3, identity) === 2
    @test keywords(3; g = identity) === native_keywords(3; g = identity) === 2

    native_vararg(xs::Core.Vararg{Int}) = xs
    qualified = @RuntimeGeneratedFunction(:(f(xs::Core.Vararg{Int}) = xs))
    explicit = @RuntimeGeneratedFunction(
        Expr(:->, Expr(:(::), :xs, Expr(:curly, GlobalRef(Core, :Vararg), :Int)), :xs)
    )
    for f in (qualified, explicit), xs in ((), (1,), (1, 2))
        @test f(xs...) === native_vararg(xs...) === xs
    end
    native_fixed(xs::FixedTail) = xs
    aliased = @RuntimeGeneratedFunction(:(f(xs::FixedTail) = xs))
    @test aliased(1, 2) === native_fixed(1, 2) === (1, 2)
    @test_throws MethodError aliased(1)
end

@testset "Annotations retain their module bindings" begin
    int_context, float_context = Module(:TypeContext), Module(:TypeContext)
    Core.eval(int_context, :(const NumberType = Int))
    Core.eval(float_context, :(const NumberType = Float64))
    signature(mod, order) =
        Expr(:->, Expr(:(::), :x, GlobalRef(mod, :NumberType)), Expr(:block, order, :x))
    for (a, b, good_a, good_b, order) in (
            (int_context, float_context, 1, 1.0, 1),
            (float_context, int_context, 1.0, 1, 2),
        )
        fa = @RuntimeGeneratedFunction(signature(a, order))
        fb = @RuntimeGeneratedFunction(signature(b, order))
        @test fa(good_a) === good_a
        @test fb(good_b) === good_b
        @test_throws MethodError fb(good_a)
        @test typeof(fa) !== typeof(fb)
        @test typeof(fb) === typeof(@RuntimeGeneratedFunction(signature(b, order)))
        args = RuntimeGeneratedFunctions.get_expression(drop_expr(fb)).args[1]
        @test args.args[2] === GlobalRef(b, :NumberType)
    end
end

module DefaultScopeTest
    using RuntimeGeneratedFunctions

    RuntimeGeneratedFunctions.init(@__MODULE__)
    const b = 9
    native_positional(a = b, b = 1) = (a, b)
    native_keywords(; a = b, b = 1) = (a, b)
    positional = @RuntimeGeneratedFunction(:(f(a = b, b = 1) = (a, b)))
    keywords = @RuntimeGeneratedFunction(:(f(; a = b, b = 1) = (a, b)))
end

@test DefaultScopeTest.positional() === DefaultScopeTest.native_positional() === (9, 1)
@test DefaultScopeTest.keywords() === DefaultScopeTest.native_keywords() === (9, 1)
@test DefaultScopeTest.positional(3) === DefaultScopeTest.native_positional(3) === (3, 1)
@test DefaultScopeTest.keywords(; b = 3) === DefaultScopeTest.native_keywords(; b = 3) === (9, 3)

module CallWorldTest
    using RuntimeGeneratedFunctions

    RuntimeGeneratedFunctions.init(@__MODULE__)
    helper(x) = x + 1
    direct = @RuntimeGeneratedFunction(:((x::Int) -> helper(x)))
    nested = @RuntimeGeneratedFunction(:(x -> (y -> helper(y))))
    saved = nested(0)
    ArgumentType = Int
    typed_expr = :((x::ArgumentType) -> x)
    typed = @RuntimeGeneratedFunction(typed_expr)
end

@test CallWorldTest.direct(1) === 2
@eval CallWorldTest helper(x::Int) = x + 100
@test CallWorldTest.direct(1) === 101
@test CallWorldTest.saved(1) === 2
@test CallWorldTest.nested(0)(1) === 101
@eval CallWorldTest ArgumentType = Float64
@test CallWorldTest.typed(41) === 41
@test_throws MethodError CallWorldTest.typed(41.0)
@test @RuntimeGeneratedFunction(CallWorldTest, CallWorldTest.typed_expr)(41.0) === 41.0

@generated function build_during_generation(::Val{N}) where {N}
    rgf = @RuntimeGeneratedFunction(:((x::Int) -> x + $N))
    return :($rgf(3))
end
@test build_during_generation(Val(11)) === 14

function evaluate_through_function_interface(f::Function, value)
    return f(value)
end

@test evaluate_through_function_interface(@RuntimeGeneratedFunction(:(x -> x + 1)), 41) == 42

du = rand(2)
u = rand(2)
p = nothing
t = nothing

@test f1(du, u, p, t) === nothing
du == u
du = rand(2)
f2(du, u, p, t)
@test du == u
du = rand(2)
@test f3(du, u, p, t) === nothing
du == u

t1 = @belapsed $f($du, $u, $p, $t)
t2 = @belapsed $f1($du, $u, $p, $t)
t3 = @belapsed $f2($du, $u, $p, $t)
t4 = @belapsed $f3($du, $u, $p, $t)

@test t1 ≈ t2 atol = 3.0e-8
@test t1 ≈ t3 atol = 3.0e-8
@test t1 ≈ t4 atol = 3.0e-8

function no_worldage()
    ex = :(
        function f(_du, _u, _p, _t)
            @inbounds _du[1] = _u[1]
            @inbounds _du[2] = _u[2]
            return nothing
        end
    )
    f1 = @RuntimeGeneratedFunction(ex)
    du = rand(2)
    u = rand(2)
    p = nothing
    t = nothing
    return f1(du, u, p, t)
end
@test no_worldage() === nothing

# Test show()
@test sprint(
    show, MIME"text/plain"(),
    @RuntimeGeneratedFunction(Base.remove_linenums!(:((x, y) -> x + y + 1)))
) ==
    """
    RuntimeGeneratedFunction(#=in $(@__MODULE__)=#, #=using $(@__MODULE__)=#, :((x, y)->begin
              x + y + 1
          end))"""

# Test with precompilation
push!(LOAD_PATH, joinpath(@__DIR__, "precomp"))
using RGFPrecompTest

@test RGFPrecompTest.f(1, 2) == 3
@test RGFPrecompTest.g(40) == 42
@test RGFPrecompTest.h(1) == 12
@test RGFPrecompTest.typed([42]) === (Int, 42)
@test_throws MethodError RGFPrecompTest.typed(["42"])
# Rebuilding the expression at runtime must hit the body cached at precompile time.
@test typeof(RuntimeGeneratedFunction(RGFPrecompTest, RGFPrecompTest, RGFPrecompTest.offset_expr())) ===
    typeof(RGFPrecompTest.h)

# Test that RuntimeGeneratedFunction with identical body expressions (but
# allocated separately) don't clobber each other when one is GC'd.
f_gc = @RuntimeGeneratedFunction(Base.remove_linenums!(:((x, y) -> x + y + 100001)))
let
    @RuntimeGeneratedFunction(Base.remove_linenums!(:((x, y) -> x + y + 100001)))
end
GC.gc()
@test f_gc(1, -1) == 100001

# Test that drop_expr works
f_drop1,
    f_drop2 = let
    ex = Base.remove_linenums!(:(x -> x - 1))
    # Construct two identical RGFs here to test the cache deduplication code
    (
        drop_expr(@RuntimeGeneratedFunction(ex)),
        drop_expr(@RuntimeGeneratedFunction(ex)),
    )
end
GC.gc()
@test f_drop1(1) == 0
@test f_drop2(1) == 0

let
    script = joinpath(@__DIR__, "shared", "drop_expr_specializations.jl")
    trace_file, trace_io = mktemp()
    close(trace_io)
    try
        run(`$julia --startup-file=no --project=$proj --trace-compile=$trace_file $script`)
        specializations = count(eachline(trace_file)) do line
            startswith(
                line, "precompile(Tuple{typeof(RuntimeGeneratedFunctions.drop_expr),"
            )
        end
        @test specializations == 0
    finally
        rm(trace_file; force = true)
    end
end

# Test that threaded use works. Cache reads happen while the caller holds
# Julia's compiler lock, so a cache that blocks there deadlocks instead of
# failing; the subprocess needs a watchdog and more than one thread.
let
    script = joinpath(@__DIR__, "shared", "threaded_rgf.jl")
    proc = run(`$julia --startup-file=no --project=$proj --threads=8 $script`; wait = false)
    watchdog = Timer(_ -> process_running(proc) && kill(proc, Base.SIGKILL), 600)
    try
        wait(proc)
    finally
        close(watchdog)
    end
    @test success(proc)
end

# Test that globals are resolved within the correct scope

module GlobalsTest
    using RuntimeGeneratedFunctions
    RuntimeGeneratedFunctions.init(@__MODULE__)

    y_in_GlobalsTest = 40
    f = @RuntimeGeneratedFunction(:(x -> x + y_in_GlobalsTest))
end

@test GlobalsTest.f(2) == 42

f_outside = @RuntimeGeneratedFunction(GlobalsTest, :(x -> x + y_in_GlobalsTest))
@test f_outside(2) == 42

@test_throws ErrorException @eval(
    module NotInitTest
    using RuntimeGeneratedFunctions
    # RuntimeGeneratedFunctions.init(@__MODULE__) # <-- missing
    f = @RuntimeGeneratedFunction(:(x -> x + y))
    end
)

# Globals that share names with the generated call's internal bindings must
# resolve in the context module's scope, not to those bindings, #34.
module InternalNameGlobals
    using RuntimeGeneratedFunctions
    RuntimeGeneratedFunctions.init(@__MODULE__)

    id = 40
    argnames = 1
    cache_tag = 0.5
    f_id = @RuntimeGeneratedFunction(:(x -> id + x))
    f_argnames = @RuntimeGeneratedFunction(:(x -> argnames + x))
    f_cache_tag = @RuntimeGeneratedFunction(:(x -> cache_tag + x))
end

module InternalNameUndefGlobals
    using RuntimeGeneratedFunctions
    RuntimeGeneratedFunctions.init(@__MODULE__)

    f_id = @RuntimeGeneratedFunction(:(x -> id))
    f_argnames = @RuntimeGeneratedFunction(:(x -> argnames))
    f_cache_tag = @RuntimeGeneratedFunction(:(x -> cache_tag))
end

@testset "Internal binding names stay hygienic" begin
    @test InternalNameGlobals.f_id(2) == 42
    @test InternalNameGlobals.f_argnames(2) == 3
    @test InternalNameGlobals.f_cache_tag(2) == 2.5
    @test_throws UndefVarError InternalNameUndefGlobals.f_id(2)
    @test_throws UndefVarError InternalNameUndefGlobals.f_argnames(2)
    @test_throws UndefVarError InternalNameUndefGlobals.f_cache_tag(2)
    @test @RuntimeGeneratedFunction(:((id) -> id + 1))(2) == 3
    @test @RuntimeGeneratedFunction(:((argnames) -> argnames + 1))(2) == 3
    @test @RuntimeGeneratedFunction(:((cache_tag) -> cache_tag + 1))(2) == 3
end

ex = :(x -> (y -> x + y))
@test @RuntimeGeneratedFunction(ex)(2)(3) === 5

@testset "Opaque rewrite distinguishes function definition heads" begin
    ex = :(
        x -> begin
            short(y) = x + y
            function long(y)
                return short(y) + 1
            end
            result = sum(long(y) for y in 1:2)
            return result
        end
    )
    @test @RuntimeGeneratedFunction(ex)(2) === 9

    empty_body = Expr(:->, Expr(:tuple), Expr(:block))
    @test @RuntimeGeneratedFunction(empty_body)() === nothing

    qualified_definition = :(x -> (Base.sin(y) = x + y))
    @test_throws "Unsupported function definition" @RuntimeGeneratedFunction(qualified_definition)
end

# used to stack overflow due to RGF calling itself, #146
f(x) = x + 1
ex = :(
    function (x)
        return f(x)
    end
)
@test @RuntimeGeneratedFunction(ex)(3) === 4

# used to call the argument tuple instead of the global function, #146
__args(x) = x + 2
ex = :(
    function (x)
        return __args(x)
    end
)
@test @RuntimeGeneratedFunction(ex)(3) === 5

ex = :(x -> (f(y::Int)::Float64 = x + y; f))
@test @RuntimeGeneratedFunction(ex)(2)(3) === 5.0

ex = :(
    x -> function (y::Int)
        return x + y
    end
)
@test @RuntimeGeneratedFunction(ex)(2)(3) === 5

ex = :(
    x -> function f(y::Int)::UInt8
        return x + y
    end
)
@test @RuntimeGeneratedFunction(ex)(2)(3) === 0x05

ex = :(x -> sum(i^2 for i in 1:x))
@test @RuntimeGeneratedFunction(ex)(3) === 14

ex = :(x -> [2i for i in 1:x])
@test @RuntimeGeneratedFunction(ex)(3) == [2, 4, 6]

# Serialization

serialize_script = joinpath(@__DIR__, "shared", "serialize_rgf.jl")
buf = IOBuffer(read(`$julia --startup-file=no --project=$proj $serialize_script`))
deserialized_f, deserialized_g, deserialized_typed, deserialized_dropped_typed = deserialize(buf)
@test deserialized_f(11) == "Hi from a separate process. x=11"
@test deserialized_f.body isa Expr
@test deserialized_g(12) == "Serialization with dropped body. y=12"
@test deserialized_g.body isa Nothing
@test deserialized_typed([42]) === (Int, 42)
@test deserialized_typed.body isa Expr
@test deserialized_dropped_typed([42]) === (Int, 42)
@test deserialized_dropped_typed.body isa Nothing
@test_throws MethodError deserialized_dropped_typed(["42"])

# deepcopy
ff = @RuntimeGeneratedFunction(:(x -> [x, x + 1]))
@test deepcopy(ff) == ff
@test deepcopy(ff) === ff

@testset "PrecompileTools 1.2 workload" begin
    mktempdir() do env
        script = joinpath(@__DIR__, "shared", "precompiletools_v1_2.jl")
        package = pkgdir(RuntimeGeneratedFunctions)
        @test success(`$julia --startup-file=no --project=$env $script $package`)
    end
end

struct PrintsAlike
    k::Float64
end
mutable struct MutablePrintsAlike
    k::Float64
end
for T in (PrintsAlike, MutablePrintsAlike)
    @eval (s::$T)(x) = s.k * x
    @eval Base.show(io::IO, ::$T) = print(io, "PrintsAlike")
end
make_scaler(k) = x -> k * x

@testset "Embedded objects are identified by type and content" begin
    for T in (PrintsAlike, MutablePrintsAlike)
        f2 = @RuntimeGeneratedFunction(:(x -> $(T(2.0))(x)))
        f3 = @RuntimeGeneratedFunction(:(x -> $(T(3.0))(x)))
        @test f2(1.0) == 2.0
        @test f3(1.0) == 3.0
        @test typeof(f2) !== typeof(f3)
    end

    g2 = @RuntimeGeneratedFunction(:(x -> $(make_scaler(2))(x)))
    g3 = @RuntimeGeneratedFunction(:(x -> $(make_scaler(3))(x)))
    @test (g2(1), g3(1)) == (2, 3)

    sym = @RuntimeGeneratedFunction(:(x -> x))
    str = @RuntimeGeneratedFunction(:(x -> "x"))
    @test (sym(1), str(1)) == (1, "x")

    i32 = @RuntimeGeneratedFunction(:(() -> $(Int32(1))))
    i64 = @RuntimeGeneratedFunction(:(() -> $(Int64(1))))
    @test i32() isa Int32
    @test i64() isa Int64
end

@testset "Equal expressions share one compiled body" begin
    for T in (PrintsAlike, MutablePrintsAlike)
        f = @RuntimeGeneratedFunction(:(x -> $(T(2.0))(x)))
        f_again = @RuntimeGeneratedFunction(:(x -> $(T(2.0))(x)))
        @test typeof(f_again) === typeof(f)
        @test f_again.body === f.body
    end
    for leaf in (big(2)^70, big(1.5), [1.0, 2.0], Vector{Any}(undef, 2), (1, :a, "b"), Int32, Vector{<:Real})
        f = @RuntimeGeneratedFunction(:(() -> $leaf))
        f_again = @RuntimeGeneratedFunction(:(() -> $(deepcopy(leaf))))
        @test typeof(f_again) === typeof(f)
    end

    # Ids must not depend on the session, or RGFs stored in pkgimages and
    # sysimages would never match the ones rebuilt at runtime.
    script = joinpath(@__DIR__, "shared", "expr_id_stability.jl")
    ids = [read(`$julia --startup-file=no --project=$proj $script`, String) for _ in 1:2]
    @test count(==('\n'), ids[1]) == 3
    @test ids[1] == ids[2]
end
