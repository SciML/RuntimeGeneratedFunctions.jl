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

mutable struct _Signature
    const expression::Expr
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
  expression whose body becomes the callable function. Positional arity and
  annotations are enforced without converting arguments. For example, a
  generated `(x::Int) -> 7` accepts `1` and throws `MethodError` for `1.0`.

# Keywords

- `opaque_closures = true`: convert closures and generators in
  `function_expression` to Julia opaque closures. This permits closures in the
  generated body, with Julia's opaque-closure semantics.

# Fields

- `body`: cached body expression while it is retained, or `nothing` after
  [`drop_expr`](@ref). The function remains callable after dropping its local
  expression reference because the cache owns the body.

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
    body::B
    function RuntimeGeneratedFunction(cache_tag, context_tag, ex; opaque_closures = true)
        def = splitdef(ex)
        args = get(def, :args, Symbol[])
        body = def[:body]
        if opaque_closures
            body = closures_to_opaque(body)
        end
        if all(arg -> arg isa Symbol, args) && !haskey(def, :whereparams) &&
                !haskey(def, :kwargs) && !haskey(def, :rtype)
            id = expr_to_id(body)
            cached = _cache_body(cache_tag, id, body)
            signature = Tuple(args)
        else
            def[:head] = haskey(def, :rtype) ? :function : :(->)
            def[:body] = body
            delete!(def, :name)
            delete!(def, :params)
            if opaque_closures
                for key in (:args, :kwargs)
                    haskey(def, key) && (def[key] = map(_opaque_default, def[key]))
                end
            end
            id, cached = _cache_signature(cache_tag, _Signature(combinedef(def)))
            signatures = _resolve_signatures(cache_tag, context_tag, Val(id))
            signature = _cache_resolved_signatures(cache_tag, context_tag, id, signatures)
        end
        return new{signature, cache_tag, context_tag, id, typeof(cached)}(cached)
    end

    # For internal use in deserialize() - doesn't check whether the body is in the cache!
    function RuntimeGeneratedFunction{
            argnames,
            cache_tag,
            context_tag,
            id,
        }(body) where {
            argnames,
            cache_tag,
            context_tag,
            id,
        }
        return new{argnames, cache_tag, context_tag, id, typeof(body)}(body)
    end
end

_body(x) = x
_body(x::_Signature) = x.expression.args[2]

Base.getproperty(f::RuntimeGeneratedFunction, name::Symbol) = _body(getfield(f, name))

_argnames(::RuntimeGeneratedFunction{a}) where {a} = a
_cache_tag(::RuntimeGeneratedFunction{a, ct}) where {a, ct} = ct
_context_tag(::RuntimeGeneratedFunction{a, ct, cx}) where {a, ct, cx} = cx
_id(::RuntimeGeneratedFunction{a, ct, cx, id}) where {a, ct, cx, id} = id

"""
    drop_expr(rgf::RuntimeGeneratedFunction)

Return a copy of `rgf` that does not retain its function body expression.
This allows the expression AST to be garbage collected while keeping the
function callable.

# Arguments

- `rgf::RuntimeGeneratedFunction`: generated function whose retained expression
  should be released.

# Returns

- A `RuntimeGeneratedFunction` with `body === nothing`. It has the same callable
  behavior as `rgf` while its cache entry remains available.

The expression can still be retrieved later using [`get_expression`](@ref) as long
as at least one `RuntimeGeneratedFunction` with the same body exists.

# Examples
```julia
ex = :((x) -> x^2)
rgf = @RuntimeGeneratedFunction(ex)
rgf_dropped = drop_expr(rgf)
rgf_dropped(2)  # Still works, returns 4
```
"""
function drop_expr(@nospecialize(rgf::RuntimeGeneratedFunction))
    # When dropping the reference to the body from an RGF, we need to upgrade
    # from a weak to a strong reference in the cache to prevent the body being
    # GC'd.
    a, ct, cx, id = _argnames(rgf), _cache_tag(rgf), _context_tag(rgf), _id(rgf)
    @lock _cache_lock begin
        cache = getfield(parentmodule(ct), _cachename)
        entry = _cache_getindex(cache, id)
        retained = _retain_cache_entry(entry)
        entry === retained || _cache_setindex!(cache, id, retained)
    end
    return RuntimeGeneratedFunction{a, ct, cx, id}(nothing)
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
    func_expr = get_expression(f)
    return print(
        io, "RuntimeGeneratedFunction(#=in $cache_mod=#, #=using $context_mod=#, ",
        repr(func_expr), ")"
    )
end

function (f::RuntimeGeneratedFunction)(args::Vararg{Any, N}; kwargs...) where {N}
    return generated_callfunc(f, (; kwargs...), args...)
end

# We'll generate a method of this function in every module which wants to use
# @RuntimeGeneratedFunction
function generated_callfunc end
function _resolve_signatures end

function generated_callfunc_body(argnames, cache_tag, context_tag, id, nargs, kwnames)
    body = _lookup_body(cache_tag, id)
    @assert body !== nothing
    if body isa _Signature
        signatures = _lookup_resolved_signatures(cache_tag, context_tag, id, argnames)
        return _signature_call(body, signatures, nargs, kwnames)
    end
    nargs == length(argnames) && isempty(kwnames) || return _wrong_signature()
    setup = (:($(argnames[i]) = @inbounds ˍ₋rgf₋args[$i]) for i in 1:nargs)
    return quote
        $(setup...)
        $(body)
    end
end

_wrong_signature() = :(throw($MethodError(ˍ₋rgf, ˍ₋rgf₋args)))

_dispatch_type(x) = typeof(x)
_dispatch_type(::Type{T}) where {T} = Type{T}
_argument_types(args::Tuple) = Tuple{map(_dispatch_type, args)...}

struct _UnboundParameter end

Base.@assume_effects :foldable function _where_parameters(actual, signature, names)
    # This is Julia's method-signature intersection, including its static
    # parameter environment (in binder order). Only the types enter staging.
    _, parameters = ccall(
        :jl_type_intersection_with_env, Any, (Any, Any), actual, signature
    )
    bindings = Dict{Symbol, Any}()
    for value in parameters
        bindings[signature.var.name] = value
        signature = signature.body
    end
    return map(name -> get(bindings, name, _UnboundParameter()), names)
end

parameter_name(param::Symbol) = param
parameter_name(param::Expr) = param.head === :comparison ? param.args[3] : first(param.args)

function _resolved_signature_expression(cache_tag, id)
    def = splitdef(_lookup_body(cache_tag, id).expression)
    arguments = map(positional_argument, get(def, :args, Any[]))
    where_params = get(def, :whereparams, [])
    types = map(arguments) do arg
        return arg.variadic ?
            Expr(:curly, GlobalRef(Core, :Vararg), arg.annotation) : arg.annotation
    end
    # Staging in the context module resolves annotations at construction time,
    # as Julia does for method definitions. Calls can specialize on those types.
    full = signature_type(types, where_params)
    first_optional = something(findfirst(arg -> arg.optional, arguments), length(arguments) + 1)
    prefixes = (
        signature_type(types[1:n], where_params) for n in (first_optional - 1):(length(types) - 1)
    )
    variadic = !isempty(arguments) && _vararg_annotation(last(arguments), where_params)
    return Expr(:call, GlobalRef(@__MODULE__, :_resolved_signature_values), variadic, full, prefixes...)
end

function _vararg_annotation(arg, where_params)
    arg.variadic && return true
    annotation = arg.annotation
    reference = annotation isa Expr && annotation.head === :curly ? first(annotation.args) : annotation
    if (reference isa Symbol || reference isa GlobalRef || (reference isa Expr && reference.head === :.)) &&
            !any(param -> parameter_name(param) === reference, where_params)
        return :($typeof($reference) === $(typeof(Vararg)))
    end
    return false
end

function _resolved_signature_values(variadic, full, prefixes...)
    tuple_type = full
    while tuple_type isa UnionAll
        tuple_type = tuple_type.body
    end
    tail = isempty(tuple_type.parameters) ? nothing : last(tuple_type.parameters)
    return (variadic || tail isa typeof(Vararg), full, prefixes...)
end

function _signature_call(signature::_Signature, signatures, nargs, kwnames)
    def = splitdef(signature.expression)
    arguments = map(positional_argument, get(def, :args, Any[]))
    vararg, expected = signatures
    fixed = length(arguments) - vararg
    required = count(arg -> !arg.optional, view(arguments, 1:fixed))
    where_params = get(def, :whereparams, [])
    if nargs < required || (!vararg && nargs > fixed)
        return _wrong_signature()
    end

    supplied = min(nargs, fixed)
    names = Tuple(map(parameter_name, where_params))
    prefix = Any[]
    if supplied < fixed
        # Dispatch the supplied prefix before evaluating any positional defaults.
        prefix_type = signatures[supplied - required + 3]
        _check_signature!(prefix, prefix_type, :ˍ₋rgf₋args, names)
    end

    bindings = Any[]
    for i in 1:fixed
        arg = arguments[i]
        value = i <= supplied ? :(@inbounds ˍ₋rgf₋args[$i]) : arg.default
        push!(bindings, :($(arg.name) = $value))
    end
    values = :ˍ₋rgf₋args
    if supplied < fixed
        values = Expr(:tuple, (arg.name for arg in view(arguments, 1:fixed))...)
    end
    if vararg
        push!(bindings, :($(last(arguments).name) = ˍ₋rgf₋args[$(fixed + 1):end]))
    end

    checks = Any[]
    _check_signature!(checks, expected, values, names)
    body = def[:body]
    if haskey(def, :rtype)
        rtype = gensym(:return_type)
        body = Expr(
            :block, :(local $rtype = $(def[:rtype])), Expr(:meta, Symbol("ret-type"), rtype), body
        )
    end
    body = _bind_keywords(get(def, :kwargs, []), kwnames, body)
    return Expr(:block, prefix..., _bind_arguments(bindings, Expr(:block, checks..., body)))
end

function _bind_arguments(bindings, body)
    # Each default sees preceding bindings, while its own name and subsequent
    # names still resolve in the enclosing scope.
    return isempty(bindings) ? body : Expr(:let, Expr(:block, bindings...), body)
end

function _checked_keyword(value, annotation)
    value isa annotation || throw(TypeError(Symbol("keyword argument"), "", annotation, value))
    return value
end

function _bind_keywords(arguments, kwnames, body)
    bindings = Any[]
    rest = nothing
    remaining = Symbol[kwnames...]
    for raw in arguments
        arg = positional_argument(raw)
        if arg.variadic
            rest = arg.name
            continue
        end
        name = QuoteNode(arg.name)
        value = if arg.name in kwnames
            filter!(!=(arg.name), remaining)
            :($getproperty(ˍ₋rgf₋kwargs, $name))
        elseif arg.optional
            arg.default
        else
            :(throw($UndefKeywordError($name)))
        end
        push!(
            bindings, :($(arg.name) = $_checked_keyword($value, $(arg.annotation)))
        )
    end
    if rest !== nothing
        values = Expr(:tuple, (Expr(:call, getproperty, :ˍ₋rgf₋kwargs, QuoteNode(k)) for k in remaining)...)
        rest_kwargs = :($NamedTuple{$(QuoteNode(Tuple(remaining)))}($values))
        push!(bindings, :($rest = $pairs($rest_kwargs)))
    elseif !isempty(remaining)
        body = _wrong_signature()
    end
    return _bind_arguments(bindings, body)
end

function signature_type(types, where_params)
    tuple = Expr(:curly, GlobalRef(Core, :Tuple), types...)
    return isempty(where_params) ? tuple : Expr(:where, tuple, where_params...)
end

function _check_signature!(checks, signature, values, names)
    actual = gensym(:argument_types)
    push!(checks, :(local $actual = $_argument_types($values)))
    push!(checks, :($actual <: $signature || $(_wrong_signature())))
    if !isempty(names)
        parameters = gensym(:parameters)
        push!(checks, :(local $parameters = $_where_parameters($actual, $signature, $(QuoteNode(names)))))
        for (i, name) in enumerate(names)
            push!(checks, :(local $name))
            push!(
                checks, :(
                    if !($parameters[$i] isa Union{$TypeVar, $_UnboundParameter})
                        $name = $parameters[$i]
                    end
                )
            )
        end
    end
    return
end

### Body caching and lookup
#
# Looking up the body of a RuntimeGeneratedFunction based on the id is a little
# complicated because we want the `id=>body` mapping to survive precompilation.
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

# `_lookup_body` runs inside the `generated_callfunc` expansion, i.e. while the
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
_tagname = Symbol("#_RGF_ModTag")

function _cache_body(cache_tag, id, body)
    return lock(_cache_lock) do
        cache = getfield(parentmodule(cache_tag), _cachename)
        # Caching is tricky when `id` is the same for different AST instances:
        #
        # 1. If a function body with the same `id` was cached previously, we need
        # to use that older instance of the body AST as the canonical one
        # rather than `body`. This ensures the lifetime of the body in the
        # cache will always cover the lifetime of all RGFs which share the same
        # `id`.
        #
        # 2. Unless we hold a separate reference to `cache[id].value`, the GC
        # can collect it (causing it to become `nothing`). So root it in a
        # local variable first.
        #
        cached_body = _cache_get(cache, id)
        if cached_body isa _NotFound
            cached_body = nothing
        elseif cached_body isa WeakRef
            # `value` may be nothing here if it was previously cached but GC'd
            cached_body = cached_body.value
        end
        if isnothing(cached_body)
            cached_body = body
            # Use a WeakRef to allow `body` to be garbage collected. (After GC, the
            # cache will still contain an empty entry with key `id`.)
            _cache_setindex!(cache, id, WeakRef(cached_body))
        end
        return cached_body
    end
end

struct _SignatureCacheEntry
    bindings::Vector{WeakRef}
    definition::Union{WeakRef, _Signature}
end

_cached_value(entry) = entry
_cached_value(entry::WeakRef) = entry.value
_cached_value(entry::_SignatureCacheEntry) = _cached_value(entry.definition)
_retain_cache_entry(entry) = _cached_value(entry)
function _retain_cache_entry(entry::_SignatureCacheEntry)
    entry.definition isa WeakRef || return entry
    return _SignatureCacheEntry(entry.bindings, entry.definition.value)
end

function _cache_signature(cache_tag, signature)
    modules = Module[]
    digest = expr_to_id(signature.expression, modules)
    return lock(_cache_lock) do
        cache = getfield(parentmodule(cache_tag), _cachename)
        slot = 1
        while true
            id = (digest, slot)
            entry = _cache_get(cache, id)
            if entry isa _NotFound
                _cache_setindex!(cache, id, _SignatureCacheEntry(WeakRef.(modules), WeakRef(signature)))
                return id, signature
            elseif length(entry.bindings) == length(modules) &&
                    all(i -> entry.bindings[i].value === modules[i], eachindex(modules))
                cached = _cached_value(entry)
                if isnothing(cached)
                    _cache_setindex!(cache, id, _SignatureCacheEntry(entry.bindings, WeakRef(signature)))
                    return id, signature
                end
                return id, cached
            end
            # The digest is stable across processes, so equal module paths hash
            # alike. Never recycle a slot for different bindings: Julia may
            # already have compiled a call for that slot even after its AST dies.
            slot += 1
        end
    end
end

function _lookup_body(cache_tag, id)
    cache = getfield(parentmodule(cache_tag), _cachename)
    body = _cache_getindex(cache, id)
    return _cached_value(body)
end

function _cache_resolved_signatures(cache_tag, context_tag, id, signatures)
    # A UnionAll can lose its static variable when used as a type parameter.
    # Keep the original signature values alongside the canonical source.
    return lock(_cache_lock) do
        cache = getfield(parentmodule(cache_tag), _cachename)
        key = (id, context_tag)
        entries = _cache_get(cache, key)
        entries isa _NotFound && (entries = ())
        slot = findfirst(existing -> existing == signatures, entries)
        if isnothing(slot)
            _cache_setindex!(cache, key, (entries..., signatures))
            slot = length(entries) + 1
        end
        return slot
    end
end

function _lookup_resolved_signatures(cache_tag, context_tag, id, slot)
    cache = getfield(parentmodule(cache_tag), _cachename)
    return _cache_getindex(cache, (id, context_tag))[slot]
end

"""
    RuntimeGeneratedFunctions.init(mod)

Initialize `mod` for runtime-generated functions.

# Arguments

- `mod::Module`: module that will cache generated expression bodies and own the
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
                    struct $_tagname end

                    # We create method of `generated_callfunc` in the user's module
                    # so that any global symbols within the body will be looked up
                    # in the user's module scope.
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
                            ˍ₋rgf₋kwargs::NamedTuple,
                            ˍ₋rgf₋args...
                        ) where {
                            ˍ₋rgf₋argnames,
                            ˍ₋rgf₋cache_tag,
                            ˍ₋rgf₋id,
                        }
                        return $RuntimeGeneratedFunctions.generated_callfunc_body(
                            ˍ₋rgf₋argnames, ˍ₋rgf₋cache_tag, $_tagname,
                            ˍ₋rgf₋id, length(ˍ₋rgf₋args), fieldnames(ˍ₋rgf₋kwargs)
                        )
                    end

                    @generated function $RuntimeGeneratedFunctions._resolve_signatures(
                            ::Type{C}, ::Type{$_tagname}, ::Val{I},
                        ) where {C, I}
                        return $RuntimeGeneratedFunctions._resolved_signature_expression(C, I)
                    end
                end
            )
        end
    end
end

###
### Utilities
###
argument_name(arg::Symbol) = arg
function argument_name(arg::Expr)
    if arg.head === :(...)
        return argument_name(only(arg.args))
    elseif arg.head === :kw || arg.head === :(=)
        return argument_name(first(arg.args))
    elseif arg.head === :(::)
        return length(arg.args) == 1 ? nothing : argument_name(first(arg.args))
    end
    throw(ArgumentError("argument malformed. Got $arg"))
end

function positional_argument(arg)
    optional = arg isa Expr && (arg.head === :kw || arg.head === :(=))
    default = optional ? last(arg.args) : nothing
    arg = optional ? first(arg.args) : arg
    variadic = arg isa Expr && arg.head === :(...)
    arg = variadic ? only(arg.args) : arg
    annotation = arg isa Expr && arg.head === :(::) ? last(arg.args) : GlobalRef(Core, :Any)
    name = argument_name(arg)
    return (;
        name = isnothing(name) ? gensym(:argument) : name,
        annotation, optional, default, variadic,
    )
end

_opaque_default(arg) = arg
function _opaque_default(arg::Expr)
    if arg.head === :kw || arg.head === :(=)
        return Expr(arg.head, first(arg.args), closures_to_opaque(last(arg.args)))
    end
    return arg
end

struct _ExpressionHashState
    seen::IdDict{Any, Int}
    modules::Union{Nothing, Vector{Module}}
end

function expr_to_id(ex, modules = nothing)
    io = IOBuffer()
    _hash_expr!(io, ex, _ExpressionHashState(IdDict{Any, Int}(), modules))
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
function _hash_module!(io, m::Module, state)
    isnothing(state.modules) || push!(state.modules, m)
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
_hash_expr!(io, x::Module, seen) = (_hash_tag!(io, 'm'); _hash_module!(io, x, seen))
function _hash_expr!(io, x::GlobalRef, seen)
    _hash_tag!(io, 'g')
    _hash_module!(io, x.mod, seen)
    return _hash_sym!(io, x.name)
end
function _hash_expr!(io, T::DataType, seen)
    _hash_tag!(io, 'D')
    _hash_module!(io, T.name.module, seen)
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
        n = get(seen.seen, x, 0)
        if n != 0
            _hash_tag!(io, '&')
            return _hash_int!(io, n)
        end
        seen.seen[x] = length(seen.seen) + 1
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

- An anonymous-function `Expr` containing the normalized argument names and the
  cached body, with argument annotations when provided.

This works even if [`drop_expr`](@ref) has been called on the function, as long as
the expression is still in the cache (i.e., at least one `RuntimeGeneratedFunction`
with the same body exists).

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
    body = _lookup_body(cache_tag, id)
    body isa _Signature && return body.expression
    return Expr(:->, Expr(:tuple, argnames...), body)
end

struct _SerializedSignature{cache_tag, context_tag}
    expression::Expr
    signatures::Tuple
    dropped::Bool
end

function Serialization.serialize(
        s::AbstractSerializer,
        f::RuntimeGeneratedFunction{argnames, cache_tag, context_tag, id, _Signature},
    ) where {argnames, cache_tag, context_tag, id}
    signatures = _lookup_resolved_signatures(cache_tag, context_tag, id, argnames)
    return serialize(
        s, _SerializedSignature{cache_tag, context_tag}(
            get_expression(f), signatures, false,
        )
    )
end

function Serialization.deserialize(
        s::AbstractSerializer, ::Type{_SerializedSignature{cache_tag, context_tag}},
    ) where {cache_tag, context_tag}
    signature = _Signature(deserialize(s))
    signatures = deserialize(s)
    dropped = deserialize(s)
    id, cached = _cache_signature(cache_tag, signature)
    slot = _cache_resolved_signatures(cache_tag, context_tag, id, signatures)
    f = RuntimeGeneratedFunction{slot, cache_tag, context_tag, id}(cached)
    return dropped ? drop_expr(f) : f
end

struct _SerializedRuntimeGeneratedFunction{argnames, cache_tag, context_tag, id, B}
    body::B
end

function Serialization.serialize(
        s::AbstractSerializer,
        ::RuntimeGeneratedFunction{
            argnames, cache_tag,
            context_tag, id, Nothing,
        }
    ) where {
        argnames,
        cache_tag,
        context_tag,
        id,
    }
    body = _lookup_body(cache_tag, id)
    if body isa _Signature
        signatures = _lookup_resolved_signatures(cache_tag, context_tag, id, argnames)
        return serialize(
            s, _SerializedSignature{cache_tag, context_tag}(
                body.expression, signatures, true,
            )
        )
    end
    proxy = _SerializedRuntimeGeneratedFunction{
        argnames, cache_tag, context_tag, id, typeof(body),
    }(body)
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
    body = deserialize(s)
    cached_body = _cache_body(cache_tag, id, body)
    return drop_expr(
        RuntimeGeneratedFunction{argnames, cache_tag, context_tag, id}(cached_body)
    )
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
    body = deserialize(s)
    B === Nothing && throw(
        ArgumentError(
            "cannot deserialize a dropped RuntimeGeneratedFunction; serialize it before calling drop_expr"
        )
    )
    cached_body = _cache_body(cache_tag, id, body)
    f = RuntimeGeneratedFunction{argnames, cache_tag, context_tag, id}(cached_body)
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
