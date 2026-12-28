module RuntimeGeneratedFunctions

using ExprTools: combinedef, splitdef
using SHA: sha1
using Serialization: Serialization, AbstractSerializer, deserialize, serialize

export RuntimeGeneratedFunction, @RuntimeGeneratedFunction, drop_expr

# `init` and `get_expression` are documented, downstream-relied-on entry points
# (see README and the `@autodocs` API page) that are intentionally not exported
# to keep them namespaced under `RuntimeGeneratedFunctions.`. Declare them public
# so downstream packages can qualify-access them and pass ExplicitImports'
# `check_all_qualified_accesses_are_public`.
@static if VERSION >= v"1.11"
    eval(Expr(:public, :init, :get_expression))
end

"""
    RuntimeGeneratedFunction(cache_module, context_module, function_expression;
        opaque_closures = true)

A callable function compiled from `function_expression` without a world-age
barrier. A `RuntimeGeneratedFunction` is a `Function`, so generic code that
accepts and invokes a `Function` can use it. It is not a named generic function:
it represents one callable method and does not participate in method dispatch.

# Arguments

- `cache_module::Module`: module that owns the cached expression. It must have
  been initialized with [`init`](@ref). During precompilation, pass the module
  currently being precompiled so the cache survives precompilation.
- `context_module::Module`: module in which global names in
  `function_expression` are resolved. It must have been initialized with
  [`init`](@ref).
- `function_expression::Expr`: an anonymous-function or function-definition
  expression whose body becomes the callable function.

# Keywords

- `opaque_closures = true`: convert closures and generators in
  `function_expression` to Julia opaque closures. This permits closures in the
  generated body, with Julia's opaque-closure semantics.

# Fields

- `definition`: cached complete function definition while it is retained, or
  `nothing` after [`drop_expr`](@ref). The function remains callable after
  dropping its local expression reference because the cache owns the definition.

# Serialization

`Serialization.serialize` preserves a runtime-generated function, including
after [`drop_expr`](@ref). A dropped function's expression is recovered from its
cache while serializing and remains dropped after deserialization.

# Examples

```julia
RuntimeGeneratedFunctions.init(@__MODULE__)
square = RuntimeGeneratedFunction(@__MODULE__, @__MODULE__, :(x -> x^2))
square(3)
```
"""
struct RuntimeGeneratedFunction{argnames, cache_tag, context_tag, id, B} <: Function
    definition::B
    callable::Function
    function RuntimeGeneratedFunction(cache_tag, context_tag, ex; opaque_closures = true)
        def = splitdef(ex)
        body = def[:body]
        if opaque_closures
            body = closures_to_opaque(body)
        end
        def[:body] = body
        definition = combinedef(def)
        id = expr_to_id(definition)
        cached_definition = _cache_definition(cache_tag, id, definition)
        callable = _get_or_compile_callable(cache_tag, context_tag, id, cached_definition)
        args = normalize_args(get(def, :args, Symbol[]))
        return new{Tuple(args), cache_tag, context_tag, id, typeof(cached_definition)}(
            cached_definition,
            callable,
        )
    end

    # For internal use in deserialize() - doesn't check whether the definition is in the cache!
    function RuntimeGeneratedFunction{
            argnames,
            cache_tag,
            context_tag,
            id,
        }(definition, callable) where {
            argnames,
            cache_tag,
            context_tag,
            id,
        }
        return new{argnames, cache_tag, context_tag, id, typeof(definition)}(
            definition,
            callable,
        )
    end
end

# Preserve the previously accessible property while naming the stored field accurately.
Base.getproperty(rgf::RuntimeGeneratedFunction, name::Symbol) =
    name === :body ? getfield(rgf, :definition) : getfield(rgf, name)

_argnames(::RuntimeGeneratedFunction{a}) where {a} = a
_cache_tag(::RuntimeGeneratedFunction{a, ct}) where {a, ct} = ct
_context_tag(::RuntimeGeneratedFunction{a, ct, cx}) where {a, ct, cx} = cx
_id(::RuntimeGeneratedFunction{a, ct, cx, id}) where {a, ct, cx, id} = id

"""
    drop_expr(rgf::RuntimeGeneratedFunction)

Return a copy of `rgf` that does not retain its function definition expression.
This allows the expression AST to be garbage collected while keeping the
function callable.

# Arguments

- `rgf::RuntimeGeneratedFunction`: generated function whose retained definition
  should be released.

# Returns

- A `RuntimeGeneratedFunction` with `definition === nothing`. It has the same callable
  behavior as `rgf` while its cache entry remains available.

The expression can still be retrieved later using [`get_expression`](@ref) as long
as at least one `RuntimeGeneratedFunction` with the same definition exists.

# Examples
```julia
ex = :((x) -> x^2)
rgf = @RuntimeGeneratedFunction(ex)
rgf_dropped = drop_expr(rgf)
rgf_dropped(2)  # Still works, returns 4
```
"""
function drop_expr(@nospecialize(rgf::RuntimeGeneratedFunction))
    # When dropping the reference to the definition from an RGF, we need to
    # upgrade from a weak to a strong reference in the cache to prevent it being
    # GC'd.
    a, ct, cx, id = _argnames(rgf), _cache_tag(rgf), _context_tag(rgf), _id(rgf)
    @lock _cache_lock begin
        cache = getfield(parentmodule(ct), _cachename)
        definition = _cache_getindex(cache, id)
        if definition isa WeakRef
            _cache_setindex!(cache, id, definition.value)
        end
    end
    return RuntimeGeneratedFunction{a, ct, cx, id}(
        nothing,
        getfield(rgf, :callable),
    )
end

function _check_rgf_initialized(mods...)
    for mod in mods
        if !isdefined(mod, _tagname)
            error(
                """You must use `RuntimeGeneratedFunctions.init(@__MODULE__)` at module
                top level before using runtime generated functions in $mod"""
            )
        end
    end
    return
end

function RuntimeGeneratedFunction(
        cache_module::Module, context_module::Module, code;
        opaque_closures = true
    )
    _check_rgf_initialized(cache_module, context_module)
    return RuntimeGeneratedFunction(
        getfield(cache_module, _tagname),
        getfield(context_module, _tagname),
        code;
        opaque_closures = opaque_closures
    )
end

"""
    @RuntimeGeneratedFunction(function_expression)
    @RuntimeGeneratedFunction(context_module, function_expression,
        opaque_closures = true)

Construct a [`RuntimeGeneratedFunction`](@ref) from a function expression using
the calling module as its cache module. Call [`init`](@ref) at the top level of
that module before expanding this macro.

# Arguments

- `function_expression::Expr`: an anonymous-function or function-definition
  expression to compile.
- `context_module::Module`: optional module in which global names in
  `function_expression` are resolved. By default, names resolve in the calling
  module.

# Keywords

- `opaque_closures = true`: convert closures and generators in the expression to
  Julia opaque closures.

# Examples

```julia
RuntimeGeneratedFunctions.init(@__MODULE__)
increment = @RuntimeGeneratedFunction(:(x -> x + 1))
increment(2)
```
"""
macro RuntimeGeneratedFunction(code)
    return quote
        RuntimeGeneratedFunction(@__MODULE__, @__MODULE__, $(esc(code)))
    end
end
macro RuntimeGeneratedFunction(context_module, code, opaque_closures = true)
    return quote
        RuntimeGeneratedFunction(
            @__MODULE__, $(esc(context_module)), $(esc(code));
            opaque_closures = $(esc(opaque_closures))
        )
    end
end

function Base.show(
        io::IO, ::MIME"text/plain",
        f::RuntimeGeneratedFunction{argnames, cache_tag, context_tag, id}
    ) where {
        argnames,
        cache_tag,
        context_tag,
        id,
    }
    cache_mod = parentmodule(cache_tag)
    context_mod = parentmodule(context_tag)
    func_expr = _lookup_definition(cache_tag, id)
    return print(
        io, "RuntimeGeneratedFunction(#=in $cache_mod=#, #=using $context_mod=#, ",
        repr(func_expr), ")"
    )
end

function (f::RuntimeGeneratedFunction)(args::Vararg{Any, N}; kwargs...) where {N}
    return generated_callfunc(f, args, (; kwargs...))
end

# We'll generate a method of this function in every module which wants to use
# @RuntimeGeneratedFunction
function generated_callfunc end

function generated_callfunc_body(cache_tag, id)
    definition = _lookup_definition(cache_tag, id)
    @assert definition !== nothing
    return Expr(
        :call,
        GlobalRef(@__MODULE__, :_invoke_callable),
        Expr(:call, GlobalRef(Core, :getfield), :ˍ₋rgf, QuoteNode(:callable)),
        :ˍ₋rgf₋args,
        :ˍ₋rgf₋kwargs,
    )
end

_invoke_callable(callable::Core.OpaqueClosure, args, kwargs) = callable(args, kwargs)
_invoke_callable(callable::Function, args, kwargs) =
    Base.invokelatest(callable, args, kwargs)

### Definition caching and lookup
#
# Looking up the definition of a RuntimeGeneratedFunction based on the id is a little
# complicated because we want the `id=>definition` mapping to survive precompilation.
# This means we need to store the mapping created by a module in that module
# itself.
#
# For that, we need a way to lookup the correct module from an instance of
# RuntimeGeneratedFunction. Modules can't be type parameters, but we can use
# any type which belongs to the module as a proxy "tag" for the module.
#
# (We could even abuse `typeof(__module__.eval)` for the tag, though this is a
# little non-robust to weird special cases like Main.eval being
# Base.MainInclude.eval.)

# `_lookup_definition` runs inside the `generated_callfunc` expansion, i.e. while the
# calling thread holds Julia's compiler lock, so it must not block: a writer
# holding `_cache_lock` can itself end up waiting on that compiler lock, since
# inserting into the cache may compile a specialization. (Yielding instead of
# blocking is no better, which is why a ReentrantLock deadlocks here too.)
#
# Reads are therefore lock-free: the cache is a stack of `Dict`s, newest first,
# none of which is mutated once published, so a reader takes the stack with one
# atomic load and probes the levels in order. Writers still serialize on
# `_cache_lock` and publish a replacement stack.
#
# Copying the whole map per insert would be O(n^2) for a package that generates
# thousands of functions, so a level is merged into the one below it only once
# it reaches half that level's size (the logarithmic method). Level sizes then
# more than double going down the stack, bounding both the reader's probes and
# the entries an insert copies at O(log n).
mutable struct _BodyCache
    @atomic levels::Vector{Dict{Any, Any}}
end
_BodyCache() = _BodyCache(Dict{Any, Any}[])

struct _NotFound end

function _cache_get(cache::_BodyCache, id)
    for level in (@atomic :acquire cache.levels)
        value = get(level, id, _NotFound())
        value isa _NotFound || return value
    end
    return _NotFound()
end

function _cache_getindex(cache::_BodyCache, id)
    value = _cache_get(cache, id)
    value isa _NotFound && throw(KeyError(id))
    return value
end

# Caller must hold `_cache_lock`.
function _cache_setindex!(cache::_BodyCache, id, value)
    levels = copy(@atomic :monotonic cache.levels)
    pushfirst!(levels, Dict{Any, Any}(id => value))
    while length(levels) > 1 && 2 * length(levels[1]) >= length(levels[2])
        # The newer level wins, so that an updated entry shadows the stale one.
        merged = merge(levels[2], levels[1])
        popfirst!(levels)
        levels[1] = merged
    end
    @atomic :release cache.levels = levels
    return value
end

_cache_lock = Threads.SpinLock()
_cachename = Symbol("#_RuntimeGeneratedFunctions_cache")
_callablename = Symbol("#_RuntimeGeneratedFunctions_callable_cache")
_tagname = Symbol("#_RGF_ModTag")

function _cache_definition(cache_tag, id, definition)
    return lock(_cache_lock) do
        cache = getfield(parentmodule(cache_tag), _cachename)
        # Caching is tricky when `id` is the same for different AST instances:
        #
        # 1. If a function definition with the same `id` was cached previously, we need
        # to use that older instance of the definition AST as the canonical one
        # rather than `definition`. This ensures the lifetime of the definition in the
        # cache will always cover the lifetime of all RGFs which share the same
        # `id`.
        #
        # 2. Unless we hold a separate reference to `cache[id].value`, the GC
        # can collect it (causing it to become `nothing`). So root it in a
        # local variable first.
        #
        cached_definition = _cache_get(cache, id)
        if cached_definition isa _NotFound
            cached_definition = nothing
        elseif cached_definition isa WeakRef
            # `value` may be nothing here if it was previously cached but GC'd
            cached_definition = cached_definition.value
        end
        if isnothing(cached_definition)
            cached_definition = definition
            # Use a WeakRef to allow `definition` to be garbage collected. (After GC, the
            # cache will still contain an empty entry with key `id`.)
            _cache_setindex!(cache, id, WeakRef(cached_definition))
        end
        return cached_definition
    end
end

function _lookup_definition(cache_tag, id)
    cache = getfield(parentmodule(cache_tag), _cachename)
    definition = _cache_getindex(cache, id)
    return definition isa WeakRef ? definition.value : definition
end

function _collect_context_globals!(x, context_module, names)
    if x isa GlobalRef
        x.mod === context_module && !startswith(String(x.name), "#") && push!(names, x.name)
    elseif x isa Expr && !(x isa QuoteNode)
        for i in eachindex(x.args)
            _collect_context_globals!(x.args[i], context_module, names)
        end
    elseif x isa Core.CodeInfo
        for i in eachindex(x.code)
            _collect_context_globals!(x.code[i], context_module, names)
        end
    end
    return x
end

@static if isdefined(Base, :generating_output)
    _generating_output() = Base.generating_output()
else
    _generating_output() = false
end

function _compile_callable(cache_tag, context_tag, definition)
    def = splitdef(definition)
    def[:args] = map(get(def, :args, Any[])) do arg
        arg isa Expr && arg.head === :(=) ? Expr(:kw, arg.args...) : arg
    end
    callable_module_name = gensym(:RGFCallableModule)
    context_alias = gensym(:RGFContext)
    method_name = gensym(:RGFCallable)
    callable_name = gensym(:RGFDispatcher)
    callable_args = gensym(:RGFArgs)
    callable_kwargs = gensym(:RGFKeywords)
    original_name = gensym(:RGFOriginal)

    def[:head] = :function
    def[:name] = method_name
    function_expression = combinedef(def)
    context_module = parentmodule(context_tag)
    expanded = Base.macroexpand(context_module, function_expression; recursive = true)
    context_lowered = Meta.lower(context_module, expanded)
    context_globals = Set{Symbol}()
    _collect_context_globals!(context_lowered, context_module, context_globals)

    invocation = Expr(
        :call,
        original_name,
        Expr(:parameters, Expr(:..., callable_kwargs)),
        Expr(:..., callable_args),
    )
    dispatcher = Expr(
        :(->),
        Expr(
            :tuple,
            Expr(:(::), callable_args, GlobalRef(Core, :Tuple)),
            Expr(:(::), callable_kwargs, GlobalRef(Core, :NamedTuple)),
        ),
        invocation,
    )
    opaque_dispatcher = if _generating_output()
        dispatcher
    else
        Expr(
            :macrocall,
            GlobalRef(Base.Experimental, Symbol("@opaque")),
            LineNumberNode(0),
            dispatcher,
        )
    end
    callable_definition = Expr(
        :let,
        Expr(:(=), original_name, method_name),
        opaque_dispatcher,
    )

    body = Expr(
        :block,
        Expr(:const, Expr(:(=), context_alias, QuoteNode(context_module))),
    )
    if !isempty(context_globals)
        selectors = map(sort!(collect(context_globals); by = String)) do name
            Expr(:., name)
        end
        import_path = Expr(:., :., context_alias)
        push!(body.args, Expr(:import, Expr(:(:), import_path, selectors...)))
    end
    push!(body.args, expanded)
    push!(body.args, Expr(:const, Expr(:(=), callable_name, callable_definition)))
    if _generating_output()
        callable_module_expression = Expr(
            :module,
            false,
            callable_module_name,
            body,
        )
        parent_module = parentmodule(cache_tag)
        Core.eval(parent_module, callable_module_expression)
        callable_module = Base.invokelatest(getfield, parent_module, callable_module_name)
    else
        callable_module = Module(callable_module_name, false, true)
        Core.eval(callable_module, body)
    end
    callable = Base.invokelatest(getfield, callable_module, callable_name)
    return callable
end

function _cache_callable(cache_tag, context_tag, id, callable)
    key = (id, context_tag)
    return lock(_cache_lock) do
        cache = getfield(parentmodule(cache_tag), _callablename)
        cached_callable = _cache_get(cache, key)
        if cached_callable isa WeakRef
            cached_callable = cached_callable.value
        elseif cached_callable isa _NotFound
            cached_callable = nothing
        end
        if isnothing(cached_callable)
            cached_callable = callable
            _cache_setindex!(cache, key, WeakRef(cached_callable))
        end
        return cached_callable
    end
end

function _get_or_compile_callable(cache_tag, context_tag, id, definition)
    cache = getfield(parentmodule(cache_tag), _callablename)
    key = (id, context_tag)
    cached_callable = _cache_get(cache, key)
    if cached_callable isa WeakRef
        cached_callable = cached_callable.value
        cached_callable !== nothing && return cached_callable
    elseif !(cached_callable isa _NotFound)
        return cached_callable
    end
    callable = _compile_callable(cache_tag, context_tag, definition)
    return _cache_callable(cache_tag, context_tag, id, callable)
end

"""
    RuntimeGeneratedFunctions.init(mod)

Initialize `mod` for runtime-generated functions.

# Arguments

- `mod::Module`: module that will cache generated function definitions and own the
  generated call method.

# Rules

Call `init` once at module top level before using
[`@RuntimeGeneratedFunction`](@ref) in `mod`, or before passing `mod` as either
the cache or context module to [`RuntimeGeneratedFunction`](@ref). Repeated calls
are idempotent. Do not call it from a local scope: it defines a generated method
in `mod` so that global names resolve in that module.

# Examples

```julia
module GeneratedFunctionsExample
using RuntimeGeneratedFunctions
RuntimeGeneratedFunctions.init(@__MODULE__)
end
```
"""
function init(mod)
    return lock(_cache_lock) do
        if !isdefined(mod, _cachename)
            mod.eval(
                quote
                    const $_cachename = $RuntimeGeneratedFunctions._BodyCache()
                    const $_callablename = $RuntimeGeneratedFunctions._BodyCache()
                    struct $_tagname end

                    # We create method of `generated_callfunc` in the user's module
                    # so that generated calls and compiled definitions use the
                    # intended module context.
                    #
                    # This is straightforward but clunky.  A neater solution should
                    # be to explicitly expand in the user's module and return a
                    # CodeInfo from `generated_callfunc`, but it seems we'd need
                    # `jl_expand_and_resolve` which doesn't exist until Julia 1.3
                    # or so. See:
                    #   https://github.com/JuliaLang/julia/pull/32902
                    #   https://github.com/NHDaly/StagedFunctions.jl/blob/master/src/StagedFunctions.jl#L30
                    # `where`-parameters are bound inside the generated body, so they need hygienic names like `ˍ₋rgf₋args`.
                    @inline @generated function $RuntimeGeneratedFunctions.generated_callfunc(
                            ˍ₋rgf::$RuntimeGeneratedFunctions.RuntimeGeneratedFunction{
                                ˍ₋rgf₋argnames,
                                ˍ₋rgf₋cache_tag,
                                $_tagname,
                                ˍ₋rgf₋id,
                            },
                            ˍ₋rgf₋args::Tuple,
                            ˍ₋rgf₋kwargs::NamedTuple,
                        ) where {
                            ˍ₋rgf₋argnames,
                            ˍ₋rgf₋cache_tag,
                            ˍ₋rgf₋id,
                        }
                        return $RuntimeGeneratedFunctions.generated_callfunc_body(
                            ˍ₋rgf₋cache_tag,
                            ˍ₋rgf₋id,
                        )
                    end
                end
            )
        end
    end
end

###
### Utilities
###
# Convert Expr objects into immutable tuples.
encode_annotation(x::Expr) = (
    :expr,
    x.head,
    Tuple(encode_annotation(arg) for arg in x.args)
)

# Handle quoted expressions.
encode_annotation(x::QuoteNode) = (
    :quote,
    encode_annotation(x.value)
)

# Preserve GlobalRef module identity in the normalized argument representation.
encode_annotation(x::GlobalRef) = (
    :globalref,
    fullname(x.mod),
    x.name,
)

# Other values, such as Symbols and integers, remain unchanged.
encode_annotation(x) = x

# Reconstruct an Expr from its tuple representation.
function decode_annotation(x::Tuple)
    if x[1] === :expr
        return Expr(
            x[2],
            (decode_annotation(arg) for arg in x[3])...
        )
    elseif x[1] === :quote
        return QuoteNode(decode_annotation(x[2]))
    elseif x[1] === :globalref
        mod = Main
        for name in x[2]
            mod = getfield(mod, name)
        end
        return GlobalRef(mod, x[3])
    end

    return x
end

decode_annotation(x) = x

normalize_args(args::Vector) = map(normalize_args, args)
normalize_args(arg::Symbol) = arg
function normalize_args(arg::Expr)
    arg.head === :... && return normalize_args(arg.args[1])
    arg.head === :(=) && return normalize_args(arg.args[1])
    arg.head === :(::) || error("argument malformed. Got $arg")
    length(arg.args) == 1 && return (nothing, encode_annotation(arg.args[1]))
    return (arg.args[1],encode_annotation(arg.args[2]))
end

function expr_to_id(ex)
    io = IOBuffer()
    _hash_expr!(io, ex, IdDict{Any, Int}())
    return Tuple(reinterpret(UInt32, sha1(take!(io))))
end

# `expr_to_id` serializes the expression to an unambiguous byte stream and hashes
# that. Leaves are encoded by type and content: `string` would conflate distinct
# values that print alike, and `objectid` depends on module build ids and
# addresses, so ids computed at runtime would stop matching the ids of RGFs baked
# into pkgimages and sysimages. Every item starts with a tag byte, and
# variable-length data is length-prefixed or NUL-terminated.
const _NumberLeaf = Union{
    Int8, Int16, Int32, Int64, Int128, UInt8, UInt16, UInt32, UInt64, UInt128,
    Float16, Float32, Float64, Bool, Char,
}
const _SimpleVector = typeof(Tuple{}.parameters)

_hash_tag!(io, tag::Char) = write(io, UInt8(tag))
_hash_int!(io, n::Integer) = write(io, n % UInt64)
# Symbols cannot contain NUL.
_hash_sym!(io, s::Symbol) = (write(io, s); write(io, 0x00))
function _hash_module!(io, m::Module)
    names = fullname(m)
    _hash_int!(io, length(names))
    for name in names
        _hash_sym!(io, name)
    end
    return
end

_hash_expr!(io, ::LineNumberNode, seen) = nothing
function _hash_expr!(io, ex::Expr, seen)
    _hash_tag!(io, '(')
    _hash_sym!(io, ex.head)
    for arg in ex.args
        _hash_expr!(io, arg, seen)
    end
    return _hash_tag!(io, ')')
end
_hash_expr!(io, x::Symbol, seen) = (_hash_tag!(io, 'y'); _hash_sym!(io, x))
function _hash_expr!(io, x::String, seen)
    _hash_tag!(io, 's')
    _hash_int!(io, sizeof(x))
    return write(io, x)
end
function _hash_expr!(io, x::_NumberLeaf, seen)
    _hash_tag!(io, 'n')
    _hash_sym!(io, nameof(typeof(x)))
    return write(io, x isa Char ? reinterpret(UInt32, x) : x)
end
_hash_expr!(io, x::Module, seen) = (_hash_tag!(io, 'm'); _hash_module!(io, x))
function _hash_expr!(io, x::GlobalRef, seen)
    _hash_tag!(io, 'g')
    _hash_module!(io, x.mod)
    return _hash_sym!(io, x.name)
end
function _hash_expr!(io, T::DataType, seen)
    _hash_tag!(io, 'D')
    _hash_module!(io, T.name.module)
    _hash_sym!(io, T.name.name)
    for p in T.parameters
        _hash_expr!(io, p, seen)
    end
    return _hash_tag!(io, ')')
end
function _hash_expr!(io, T::Union, seen)
    _hash_tag!(io, 'U')
    _hash_expr!(io, T.a, seen)
    return _hash_expr!(io, T.b, seen)
end
function _hash_expr!(io, T::UnionAll, seen)
    _hash_tag!(io, 'A')
    _hash_expr!(io, T.var, seen)
    return _hash_expr!(io, T.body, seen)
end
function _hash_expr!(io, v::TypeVar, seen)
    _hash_tag!(io, 'V')
    _hash_sym!(io, v.name)
    _hash_expr!(io, v.lb, seen)
    return _hash_expr!(io, v.ub, seen)
end
_hash_expr!(io, ::Type{Union{}}, seen) = _hash_tag!(io, 'B')
# These wrap a pointer to their data, which would otherwise be hashed by address.
function _hash_expr!(io, x::Union{BigInt, BigFloat}, seen)
    _hash_tag!(io, 'b')
    _hash_expr!(io, typeof(x), seen)
    x isa BigFloat && _hash_int!(io, precision(x))
    return _hash_expr!(io, string(x), seen)
end

@static if isdefined(Core, :GenericMemory)
    _is_array_like(x) = x isa Array || x isa Core.GenericMemory
else
    _is_array_like(x) = x isa Array
end

function _hash_expr!(io, @nospecialize(x), seen)
    T = typeof(x)
    if ismutabletype(T)
        n = get(seen, x, 0)
        if n != 0
            _hash_tag!(io, '&')
            return _hash_int!(io, n)
        end
        seen[x] = length(seen) + 1
    end
    _hash_tag!(io, 'o')
    _hash_expr!(io, T, seen)
    if isprimitivetype(T)
        write(io, Ref(x))
    elseif _is_array_like(x)
        for d in size(x)
            _hash_int!(io, d)
        end
        if isprimitivetype(eltype(x))
            write(io, x)
        else
            for i in eachindex(x)
                if isassigned(x, i)
                    _hash_expr!(io, x[i], seen)
                else
                    _hash_tag!(io, '#')
                end
            end
        end
    elseif x isa _SimpleVector
        for i in eachindex(x)
            _hash_expr!(io, x[i], seen)
        end
    elseif nfields(x) == 0 && sizeof(x) > 0
        # Opaque storage we cannot inspect; identity is the only safe key.
        _hash_tag!(io, '@')
        _hash_int!(io, objectid(x))
    else
        for i in 1:nfields(x)
            if isdefined(x, i)
                _hash_expr!(io, getfield(x, i), seen)
            else
                _hash_tag!(io, '#')
            end
        end
    end
    return _hash_tag!(io, ')')
end

@nospecialize

closures_to_opaque(x, _ = nothing) = x
_tconvert(T, x) = Expr(:(::), Expr(:call, GlobalRef(Base, :convert), T, x), T)
function closures_to_opaque(ex::Expr, return_type = nothing)
    head, args = ex.head, ex.args
    fdef = if head === :function || head === :(=) || head === :(->)
        splitdef(ex; throw = false)
    else
        nothing
    end
    if fdef !== nothing
        body = get(fdef, :body, nothing)
        if haskey(fdef, :rtype)
            body = _tconvert(fdef[:rtype], closures_to_opaque(body, fdef[:rtype]))
            delete!(fdef, :rtype)
        else
            body = closures_to_opaque(body)
        end
        fdef[:head] = :(->)
        fdef[:body] = body
        name = get(fdef, :name, nothing)
        name !== nothing && delete!(fdef, :name)
        opaque = Expr(:., Expr(:., :Base, QuoteNode(:Experimental)), QuoteNode(Symbol("@opaque")))
        _ex = Expr(:macrocall, opaque, LineNumberNode(0), combinedef(fdef))
        # TODO: emit named opaque closure for better stacktraces
        # (ref https://github.com/JuliaLang/julia/pull/40242)
        if name !== nothing
            name isa Symbol ||
                error("Unsupported function definition `$ex` in RuntimeGeneratedFunction.")
            _ex = Expr(:(=), name, _ex)
        end
        return _ex
    elseif head === :generator
        f_args = Expr(:tuple)
        f_args.args = Any[x.args[1] for x in args[2:end]]
        iters = Any[x.args[2] for x in args[2:end]]
        new_ex = Expr(
            :call, GlobalRef(Base, :Generator),
            closures_to_opaque(Expr(:(->), f_args, args[1]))
        )
        append!(new_ex.args, iters)
        return new_ex
    elseif head === :opaque_closure
        return closures_to_opaque(args[1])
    elseif head === :return && return_type !== nothing
        return Expr(
            :return,
            _tconvert(return_type, closures_to_opaque(args[1], return_type))
        )
    end
    new_ex = Expr(head)
    new_ex.args = Any[closures_to_opaque(x, return_type) for x in args]
    return new_ex
end

"""
    get_expression(rgf::RuntimeGeneratedFunction)

Retrieve the function expression from a `RuntimeGeneratedFunction`.

# Arguments

- `rgf::RuntimeGeneratedFunction`: generated function whose source expression is
  requested.

# Returns

- The complete cached function definition expression.

This works even if [`drop_expr`](@ref) has been called on the function, as long as
the expression is still in the cache (i.e., at least one `RuntimeGeneratedFunction`
with the same definition exists).

# Examples
```julia
ex = :((x) -> x^2)
rgf = @RuntimeGeneratedFunction(ex)
RuntimeGeneratedFunctions.get_expression(rgf)
# Returns: :((x,) -> x ^ 2)
```
"""
function get_expression(
        rgf::RuntimeGeneratedFunction{
            argnames, cache_tag,
            context_tag, id, B,
        }
    ) where {
        argnames,
        cache_tag,
        context_tag,
        id,
        B,
    }
    return _lookup_definition(cache_tag, id)
end

struct _SerializedRuntimeGeneratedFunction{argnames, cache_tag, context_tag, id, B}
    definition::B
    dropped::Bool
end

function Serialization.serialize(
        s::AbstractSerializer,
        f::RuntimeGeneratedFunction{
            argnames, cache_tag,
            context_tag, id, B,
        }
    ) where {
        argnames,
        cache_tag,
        context_tag,
        id,
        B,
    }
    dropped = B === Nothing
    definition = dropped ? _lookup_definition(cache_tag, id) : getfield(f, :definition)
    proxy = _SerializedRuntimeGeneratedFunction{
        argnames, cache_tag, context_tag, id, typeof(definition),
    }(definition, dropped)
    return serialize(s, proxy)
end

function Serialization.deserialize(
        s::AbstractSerializer,
        ::Type{
            _SerializedRuntimeGeneratedFunction{
                argnames, cache_tag,
                context_tag, id, B,
            },
        }
    ) where {
        argnames,
        cache_tag,
        context_tag,
        id,
        B,
    }
    definition = deserialize(s)
    dropped = deserialize(s)
    cached_definition = _cache_definition(cache_tag, id, definition)
    callable = _get_or_compile_callable(
        cache_tag,
        context_tag,
        id,
        cached_definition,
    )
    f = RuntimeGeneratedFunction{argnames, cache_tag, context_tag, id}(
        cached_definition,
        callable,
    )
    return dropped ? drop_expr(f) : f
end

function Serialization.deserialize(
        s::AbstractSerializer,
        ::Type{
            <:RuntimeGeneratedFunction{
                argnames, cache_tag,
                context_tag, id, B,
            },
        }
    ) where {
        argnames,
        cache_tag,
        context_tag,
        id,
        B,
    }
    definition = deserialize(s)
    B === Nothing && throw(
        ArgumentError(
            "cannot deserialize a dropped RuntimeGeneratedFunction; serialize it before calling drop_expr"
        )
    )
    cached_definition = _cache_definition(cache_tag, id, definition)
    callable = _get_or_compile_callable(
        cache_tag,
        context_tag,
        id,
        cached_definition,
    )
    f = RuntimeGeneratedFunction{argnames, cache_tag, context_tag, id}(
        cached_definition,
        callable,
    )
    return f
end

# Match Julia functions: runtime-generated functions are immutable callable values.
Base.deepcopy_internal(f::RuntimeGeneratedFunction, ::IdDict) = f

@specialize

using PrecompileTools: @compile_workload, @setup_workload

init(@__MODULE__)

@setup_workload begin
    @compile_workload begin
        increment = RuntimeGeneratedFunction(@__MODULE__, @__MODULE__, :(x -> x + 1))
        increment(41)
        get_expression(increment)
        drop_expr(increment)
    end
end

end
