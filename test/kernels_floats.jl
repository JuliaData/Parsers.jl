# Adapted from CSV.jl's kernel value-layer differentials (kernel/test_values.jl):
# Base.parse / Dates are the ORACLES here — every kernel must agree bit-for-bit
# with the oracle on the accept-set; deliberate deltas are pinned explicitly.
using Test, Random, Dates, Parsers

module DecomposeRef
using Parsers: DecParts, RC_OK, RC_INVALID, _decimalexponentdigit,
               _signeddecimalexponent, _decparts
function _decompose_ref(buf::Vector{UInt8}, i::Int, j::Int, decimal::UInt8)
        spanstart = i
        neg = false
        @inbounds if i <= j
            b = buf[i]
            neg = b == UInt8('-')
            (neg | (b == UInt8('+'))) && (i += 1)
        end
        i > j && return (DecParts(0, 0, 0, false, neg, 0), RC_INVALID)
        mant = zero(UInt64)
        ndig = 0
        exp10 = 0
        truncated = false
        sawdigit = false
        sawpoint = false
        digstart = 0
        @inbounds while i <= j
            b = buf[i]
            d = b - UInt8('0')
            if d <= 0x09
                sawdigit = true
                if !(ndig == 0 && d == 0x00)         # skip leading zeros entirely
                    digstart == 0 && (digstart = i)
                    if ndig < 19
                        mant = mant * 10 + d
                        ndig += 1
                    else
                        truncated |= d != 0x00
                        ndig += 1
                        sawpoint || (exp10 += 1)     # dropped integer digit
                        i += 1
                        continue
                    end
                end
                sawpoint && ndig <= 19 && (exp10 -= 1)
            elseif b == decimal && !sawpoint
                sawpoint = true
            elseif (b == UInt8('e')) | (b == UInt8('E'))
                sawdigit || return (DecParts(0, 0, 0, false, neg, 0), RC_INVALID)
                i += 1
                eneg = false
                @inbounds if i <= j
                    eb = buf[i]
                    eneg = eb == UInt8('-')
                    (eneg | (eb == UInt8('+'))) && (i += 1)
                end
                i > j && return (DecParts(0, 0, 0, false, neg, 0), RC_INVALID)
                e = zero(UInt64)
                @inbounds while i <= j
                    ed = buf[i] - UInt8('0')
                    ed > 0x09 && return (DecParts(0, 0, 0, false, neg, 0), RC_INVALID)
                    e = _decimalexponentdigit(e, ed)
                    i += 1
                end
                exp10 = Int128(exp10) + _signeddecimalexponent(e, eneg)
                return (_decparts(mant, exp10, ndig, truncated, neg,
                                  digstart, spanstart), RC_OK)
            else
                return (DecParts(0, 0, 0, false, neg, 0), RC_INVALID)
            end
            i += 1
        end
        sawdigit || return (DecParts(0, 0, 0, false, neg, 0), RC_INVALID)
        return (_decparts(mant, exp10, ndig, truncated, neg, digstart,
                          spanstart), RC_OK)
    end

end

@testset "parsefloat64: pinned adversaries" begin
    cases = [
        "0.0", "-0.0", "1.0", "0.1", "2.5", "1e0", "1e1", "1e-1", "1E5",
        "1.7976931348623157e308",      # maxfloat
        "1.7976931348623159e308",      # rounds to Inf
        "4.9406564584124654e-324",     # min subnormal
        "5e-324", "4.9e-324", "2.4703282292062327e-324",  # subnormal boundary (rounds to 0)
        "2.2250738585072014e-308",     # min normal
        "2.2250738585072011e-308",     # the notorious PHP hang value
        "9007199254740993",            # 2^53+1 (halfway)
        "9007199254740993.0",
        "1.00000000000000011102230246251565404236316680908203125",  # exactly representable long
        "0.500000000000000166533453693773481063544750213623046875",
        "1e308", "1e309", "1e-308", "1e-309", "1e-400", "1e400",
        "123456789012345678901234567890.123456789e-25",
        "3.141592653589793", "2.718281828459045",
        "0.000001", "1000000.0", "1e23", "8.98846567431158e307",
        "1" * "0"^100, "0." * "0"^100 * "1e103",
        # 768-digit halfway stress: forces the SDC tier
        "0." * "5"^400, "1." * "0"^300 * "1",
        "7.2057594037927933e16",
        "Inf", "-Inf", "+inf", "INFINITY", "-infinity", "NaN", "-nan", "+NAN",
    ]
    for s in cases
        v, rc = pflt(s)
        o = tryparse(Float64, s)
        if o === nothing
            # Base rejects ERANGE both directions; the kernel reports it as a
            # RANGE code and still hands back the ±Inf / ±0 it rounded to
            @test (rc == Parsers.RC_OVERFLOW && isinf(v)) || (rc == Parsers.RC_UNDERFLOW && v == 0.0)
        else
            @test rc == Parsers.RC_OK
            @test (isnan(v) && isnan(o)) || reinterpret(UInt64, v) == reinterpret(UInt64, o)
        end
    end
    # Compact subnormals are an Eisel-Lemire case, not an exact-decimal case.
    # This route pin prevents a few real tier-3 calls from dominating a corpus
    # benchmark and being mistaken for wrapper/compiler overhead.
    for s in ("5e-324", "4.9e-324", "2.4703282292062327e-324",
              "1e-320", "2.2250738585072011e-308")
        v, rc, done = Parsers._parsefloat_core(Float64, b(s), 1, ncodeunits(s), UInt8('.'))
        @test rc == (v == 0 ? Parsers.RC_UNDERFLOW : Parsers.RC_OK)   # the tie at 2^-1075 rounds to 0
        @test done
    end
    # Exact midpoint between zero and the minimum subnormal is 2^-1075.
    # Put the deciding ±1 decimal digit beyond HPD's 800 stored significant
    # digits. This pins both the 768-digit decision bound and sticky-tail use.
    decfrac(n, scale) = (d = string(n); "0." * "0"^(scale - length(d)) * d)
    midpoint = big(5)^1075 * big(10)^49
    for (n, bits) in ((midpoint - 1, UInt64(0)),
                      (midpoint, UInt64(0)),
                      (midpoint + 1, UInt64(1)))
        s = decfrac(n, 1124)
        buf = b(s)
        @test !Parsers._parsefloat_core(Float64, buf, 1, length(buf), UInt8('.'))[3]
        v, rc = Parsers.parsefloat64(buf, 1, length(buf))
        @test rc == (bits == 0 ? Parsers.RC_UNDERFLOW : Parsers.RC_OK)
        @test reinterpret(UInt64, v) == bits
    end
    for s in ("", ".", "-", "e5", "1e", "1e+", "1..2", "1.2.3", "1f5", " 1.0", "1.0 ", "nanx", "infs")
        @test pflt(s)[2] == Parsers.RC_INVALID
    end
end

# The midpoint between `x` and the next value up, as an integer `n` scaled by
# 10^-f. Above floatmax the next value is floatmax plus one ulp, the overflow
# threshold.
function sdc_midpoint(x::T) where {T <: AbstractFloat}
    lo = Rational{BigInt}(x)
    hi = isfinite(nextfloat(x)) ? Rational{BigInt}(nextfloat(x)) :
                                  2lo - Rational{BigInt}(prevfloat(x))
    q = (lo + hi) // 2
    f = trailing_zeros(denominator(q))     # q = n / 2^f = n * 5^f / 10^f
    return numerator(q) * big(5)^f, f
end
sdc_decimal(n::BigInt, f::Int) =
    (s = lpad(string(n), f + 1, '0'); s[1:end-f] * "." * s[end-f+1:end])

# Cost of the simple-decimal-conversion tier against the fast path on the same
# digits, measured in one process, so code coverage and the machine slow both
# sides alike. The slow tokens have 22 digits next to a Float64 rounding
# boundary at large exponents; at these smaller exponents Eisel-Lemire decides
# the same digits. Scaling by many bits per pass keeps the ratio in the
# hundreds; one bit per pass puts it above 10,000.
function sdc_cost_ratio()
    slow = ("1.000000000000000126855e300", "1.000000000000000107949e-300",
            "2.500000000000000100292e-200")
    fast = ("1.000000000000000126855e30", "1.000000000000000107949e-30",
            "2.500000000000000100292e-20")
    run(toks, n) = for _ in 1:n, t in toks; Parsers.parse(Float64, t); end
    run(slow, 1); run(fast, 1)
    tslow = minimum(@elapsed(run(slow, 100)) for _ in 1:3) / 100
    tfast = minimum(@elapsed(run(fast, 10_000)) for _ in 1:3) / 10_000
    return tslow / tfast
end

# HPD digits d₁…dₙ and point dp hold 0.d₁…dₙ × 10^dp.
function sdc_hpd(digits::AbstractString, dp::Int)
    h = Parsers.HPD()
    for k in 1:Parsers.SDC_MAXDIG
        Parsers._setdigit!(h, k, 0x00)
    end
    for (k, c) in enumerate(digits)
        Parsers._setdigit!(h, k, UInt8(c - '0'))
    end
    h.n = length(digits)
    h.dp = dp
    h.sticky = false
    return h
end
function sdc_allocated(::Type{T}, buf) where {T}
    Parsers._sdc(T, buf, 1, length(buf), false, UInt8('.'))
    return @allocated Parsers._sdc(T, buf, 1, length(buf), false, UInt8('.'))
end
sdc_digits(h) = [Parsers._digit(h, k) for k in 1:h.n]
sdc_value(h) = h.n == 0 ? big(0) // 1 :
    parse(BigInt, String(sdc_digits(h) .+ UInt8('0'))) * (big(10)^max(h.dp, 0) // big(10)^(h.n - min(h.dp, 0)))

@testset "simple decimal conversion: binary shifts" begin
    rng = Random.MersenneTwister(0x5dc)
    for k in 1:Parsers._SDC_MAXSHIFT
        @test Parsers._pow5decimal(k) == reverse(digits(UInt8, big(5)^k))
        # digits equal to, just below and just above those of 5^k decide how many
        # digits a left shift adds
        p = big(5)^k
        for s in (string(p), string(p - 1), string(p + 1), "1", "9",
                  string(rand(rng, 1:9)) * String(rand(rng, '0':'9', rand(rng, 0:60))))
            s = rstrip(s, '0')
            for dp in (-3, 0, 2)
                h = sdc_hpd(s, dp)
                v = sdc_value(h)
                Parsers._hpdleftshift!(h, k)
                @test sdc_value(h) == v * big(2)^k
                @test Parsers._digit(h, 1) != 0 && Parsers._digit(h, h.n) != 0 && !h.sticky
                h = sdc_hpd(s, dp)
                Parsers._hpdrightshift!(h, k)
                @test sdc_value(h) == v / big(2)^k
                @test Parsers._digit(h, 1) != 0 && Parsers._digit(h, h.n) != 0 && !h.sticky
            end
        end
    end
    # zero stays zero
    h = sdc_hpd("", 0)
    Parsers._hpdrightshift!(h, 7)
    @test h.n == 0 && h.dp == 0
end

@testset "simple decimal conversion tier" begin
    # Midpoints between neighbours that only the exact tier can separate: long
    # tokens (past the 256-bit comparison) and short ones at large exponents.
    for T in (Float16, Float32, Float64)
        for x in (zero(T), nextfloat(zero(T)), prevfloat(floatmin(T)), floatmin(T),
                  T(3) * floatmin(T), floatmax(T) / T(3), prevfloat(floatmax(T)), floatmax(T))
            next = isfinite(nextfloat(x)) ? nextfloat(x) : T(Inf)
            tie = iseven(reinterpret(Unsigned, x)) ? x : next
            n, f = sdc_midpoint(x)
            p = big(10)^100
            cases = [sdc_decimal(n, f) => tie,
                     sdc_decimal(n * p + 1, f + 100) => next,
                     sdc_decimal(n * p - 1, f + 100) => x]
            if T === Float64 && !iszero(x)
                # 22 significant digits, truncated below the midpoint and one unit above it
                digits = string(n)
                cut = parse(BigInt, digits[1:22])
                e = length(digits) - 22 - f
                push!(cases, string(cut, "e", e) => x, string(cut + 1, "e", e) => next)
            end
            for (tok, want) in cases
                buf = b(tok)
                @test Parsers.parsefloat(T, buf, 1, length(buf))[1] === want
                @test Parsers._sdc(T, buf, 1, length(buf), false, UInt8('.')) === want
                @test Parsers._sdc(T, buf, 1, length(buf), true, UInt8('.')) === -want
            end
        end
    end
    # The bound is calibrated on 64-bit hosts.
    Sys.WORD_SIZE == 64 && @test sdc_cost_ratio() < 1000
    # The exact tier keeps its digits on the stack.
    for T in (Float16, Float32, Float64)
        for tok in ("1.000000000000000126855e300", "2.500000000000000100292e-200",
                    sdc_decimal(sdc_midpoint(floatmin(T))...))
            buf = b(tok)
            @test sdc_allocated(T, buf) == 0
        end
    end
    h = Parsers.HPD()
    @test_throws BoundsError Parsers._digit(h, 0)
    @test_throws BoundsError Parsers._setdigit!(h, Parsers.SDC_MAXDIG + 1, 0x00)
    h = sdc_hpd("5", 0)
    @test_throws "shift 0 is outside 1:$(Parsers._SDC_MAXSHIFT)" Parsers._hpdleftshift!(h, 0)
    @test_throws "outside" Parsers._hpdleftshift!(h, Parsers._SDC_MAXSHIFT + 1)
    @test_throws "outside" Parsers._hpdrightshift!(h, 0)
    @test_throws "outside" Parsers._hpdrightshift!(h, Parsers._SDC_MAXSHIFT + 1)
end

# Midpoint cut of `x` to k significant digits, plus d units in the last kept digit.
function midpointcut(x::T, k::Int, d::Int) where {T}
    hi = Rational{BigInt}(nextfloat(x))
    m = (Rational{BigInt}(x) + hi) // 2
    f = trailing_zeros(denominator(m))
    digits = string(numerator(m) * big(5)^f)
    length(digits) <= k && return string(digits, "e", -f)
    return string(parse(BigInt, digits[1:k]) + d, "e", length(digits) - k - f)
end

@testset "exact midpoint check with big integers" begin
    # Tokens next to a rounding boundary that don't fit `_u256midpointcmp`'s 256 bits.
    for (T, tok) in ((Float64, "1.000000000000000126855e300"), (Float64, "1.000000000000000107949e-300"),
                     (Float64, "2.500000000000000100292e-200"), (Float64, "2694487407828298809634e283"),
                     (Float64, "112829091912822054530018e-321"), (Float32, "1313391940663205376071098e7"))
        buf = Vector{UInt8}(tok)
        v = Parsers.parse(T, tok)
        @test v === Parsers._sdc(T, buf, 1, length(buf), false, UInt8('.'))
        U = T === Float64 ? UInt64 : UInt32
        above, ok1 = Parsers._bigmidpointcmp(T, buf, 1, length(buf), UInt8('.'), UInt64(reinterpret(U, prevfloat(v))))
        below, ok2 = Parsers._bigmidpointcmp(T, buf, 1, length(buf), UInt8('.'), UInt64(reinterpret(U, v)))
        @test ok1 && ok2 && above >= 0 && below <= 0
    end
    # Hard tokens across both ends of the exponent range agree with the decimal-shift tier.
    rng = Random.Xoshiro(7)
    agree = true
    for T in (Float64, Float32), _ in 1:400
        lo, hi = exponent(floatmin(T)), exponent(floatmax(T)) - 1
        x = ldexp(one(T) + T(rand(rng)), rand(rng) < 0.5 ? rand(rng, hi-30:hi) : rand(rng, lo:lo+30))
        tok = midpointcut(x, rand(rng, 17:30), rand(rng, -1:1))
        buf = Vector{UInt8}(tok)
        agree &= Parsers.parse(T, tok) === Parsers._sdc(T, buf, 1, length(buf), false, UInt8('.'))
    end
    @test agree
    # Past the digit limit the decimal-shift tier decides.
    long = "1." * "0"^(Parsers._BIGMID_MAXDIG + 50) * "1"
    @test !Parsers._bigmidpointcmp(Float64, Vector{UInt8}(long), 1, length(long), UInt8('.'), reinterpret(UInt64, 1.0))[2]
    @test Parsers.parse(Float64, long) === 1.0
    # A comparand wider than the limb capacity also leaves it to the decimal-shift tier:
    # 799 nines shifted left by 53 bits need 2708 bits.
    wide = Vector{UInt8}("9"^799)
    @test !Parsers._bigmidpointcmp(Float64, wide, 1, length(wide), UInt8('.'), reinterpret(UInt64, 1.0))[2]
    x = Parsers._bignat(UInt64(1))
    @test_throws BoundsError Parsers._limb(x, 0)
    @test_throws BoundsError Parsers._setlimb!(x, Parsers._BIGMID_LIMBS + 1, UInt64(0))
end

function tryparse_allocated(::Type{T}, s) where {T}
    Parsers.tryparse(T, s)
    return @allocated Parsers.tryparse(T, s)
end

@testset "tryparse does not allocate on tokens for the exact tiers" begin
    for T in (Float16, Float32, Float64)
        U = Base.uinttype(T)
        toks = ["1.000000000000000126855e300", "2.5000000000000001002923e-200",
                "2.4703282292062327208e-324"]
        # Midpoints with a 1 appended up to 100 digits further out, within 799 digits:
        # too long for 256 bits, so the big-integer midpoint check decides them.
        for x in (nextfloat(zero(T)), floatmin(T), floatmax(T) / T(3))
            n, f = sdc_midpoint(x)
            k = min(100, Parsers._BIGMID_MAXDIG - 1 - ndigits(n))
            tok = sdc_decimal(n * big(10)^k + 1, f + k)
            buf = b(tok)
            lower = UInt64(reinterpret(U, x))
            @test !Parsers._u256midpointcmp(T, buf, 1, length(buf), UInt8('.'), lower)[2]
            @test Parsers._bigmidpointcmp(T, buf, 1, length(buf), UInt8('.'), lower) == (1, true)
            @test Parsers.tryparse(T, tok) === nextfloat(x)
            push!(toks, tok)
        end
        # Past the big-integer check's digit limit: the decimal-shift tier.
        push!(toks, "1." * "0"^(Parsers._BIGMID_MAXDIG + 50) * "1")
        for tok in toks, s in (tok, "-" * tok)
            @test tryparse_allocated(T, s) == 0
        end
    end
end

@testset "parsefloat64: exact-halfway band stays in Eisel-Lemire (round-half-even in-line)" begin
    # odd 16-digit integers just above 2^53 are exact ties between doubles;
    # they used to trip to the 800-digit tier (2.4 µs each). Bit-exact vs Base
    # across the band, ties above 2^54, decimal .5 ties, and ties under the
    # exact-product exponent range -4..23.
    okall = true
    # Int64(2)^k: bare 2^k wraps to 0 on 32-bit Int and the band degrades to tiny integers
    for x in (Int64(2)^53 + 1):2:(Int64(2)^53 + 40_001)
        s = string(x); v, rc = pflt(s)
        okall &= rc == Parsers.RC_OK && reinterpret(UInt64, v) == reinterpret(UInt64, parse(Float64, s))
    end
    for x in (Int64(2)^54 + 2):4:(Int64(2)^54 + 40_002)
        s = string(x); v, rc = pflt(s)
        okall &= rc == Parsers.RC_OK && reinterpret(UInt64, v) == reinterpret(UInt64, parse(Float64, s))
    end
    for x in (Int64(2)^52):(Int64(2)^52 + 20_000)
        s = string(x) * ".5"; v, rc = pflt(s)
        okall &= rc == Parsers.RC_OK && reinterpret(UInt64, v) == reinterpret(UInt64, parse(Float64, s))
    end
    rng = MersenneTwister(9)
    for _ in 1:40_000
        s = string((Int64(2)^53 + 1) + 2 * rand(rng, Int64(0):Int64(10)^6)) * "e" * string(rand(rng, -4:23)); v, rc = pflt(s)
        okall &= rc == Parsers.RC_OK && reinterpret(UInt64, v) == reinterpret(UInt64, parse(Float64, s))
    end
    @test okall
    # and it must not touch tier 3: the tie resolves in the fast core
    @test Parsers._parsefloat_core(Float64, b("9007199254740993"), 1, 16, UInt8('.'))[3] == true
end

@testset "parsefloat64: round-trip (shortest repr) differential" begin
    rng = MersenneTwister(7)
    n = 0
    while n < 300_000
        bits = rand(rng, UInt64)
        x = reinterpret(Float64, bits)
        (isnan(x) || isinf(x)) && continue
        n += 1
        s = string(x)                       # Ryu shortest — must round-trip exactly
        v, rc = pflt(s)
        @test rc == Parsers.RC_OK
        @test reinterpret(UInt64, v) == reinterpret(UInt64, x)
    end
end

@testset "parsefloat64: random decimal-string differential vs Base" begin
    rng = MersenneTwister(11)
    for _ in 1:150_000
        mant = String(rand(rng, '0':'9', rand(rng, 1:24)))
        frac = rand(rng, Bool) ? "." * String(rand(rng, '0':'9', rand(rng, 1:24))) : ""
        ex = rand(rng, Bool) ? "e" * string(rand(rng, -330:330)) : ""
        s = (rand(rng, Bool) ? "-" : "") * mant * frac * ex
        v, rc = pflt(s)
        o = tryparse(Float64, s)
        if o === nothing
            @test (rc == Parsers.RC_OVERFLOW && isinf(v)) || (rc == Parsers.RC_UNDERFLOW && v == 0.0)
        else
            @test rc == Parsers.RC_OK
            @test (isnan(v) && isnan(o)) || reinterpret(UInt64, v) == reinterpret(UInt64, o)
        end
    end
    # long-mantissa SDC pressure
    for _ in 1:2_000
        # Cross the 800-digit storage cap in the general differential corpus.
        s = "0." * String(rand(rng, '0':'9', rand(rng, 100:1_200))) * "e" * string(rand(rng, -300:300))
        v, rc = pflt(s)
        o = tryparse(Float64, s)
        if o === nothing
            @test (rc == Parsers.RC_OVERFLOW && isinf(v)) || (rc == Parsers.RC_UNDERFLOW && v == 0.0)
        else
            @test rc == Parsers.RC_OK
            @test (isnan(v) && isnan(o)) || reinterpret(UInt64, v) == reinterpret(UInt64, o)
        end
    end
end

@testset "_decompose: phase-structured ≡ byte-loop reference (DecParts field-exact)" begin
    rng = MersenneTwister(0x16f10a7)
    alphabet = ['0':'9'; '0'; '0'; '.'; 'e'; 'E'; '-'; '+'; 'x'; ' ']
    okall = true
    for it in 1:150_000
        kind = rand(rng, 1:5)
        s = kind == 1 ? String(rand(rng, '0':'9', rand(rng, 1:25))) *
                        (rand(rng, Bool) ? "." * String(rand(rng, '0':'9', rand(rng, 0:25))) : "") *
                        (rand(rng, Bool) ? "e" * string(rand(rng, -40:40)) : "") :
            kind == 2 ? "0" ^ rand(rng, 0:12) * "." * "0" ^ rand(rng, 0:12) * String(rand(rng, '0':'9', rand(rng, 0:30))) :
            kind == 3 ? String(rand(rng, alphabet, rand(rng, 1:20))) :
            kind == 4 ? (rand(rng, Bool) ? "-" : "+") * String(rand(rng, '0':'9', rand(rng, 1:40))) * "." *
                        String(rand(rng, '0':'9', rand(rng, 1:40))) * "e" * string(rand(rng, -400:400)) :
                        String(rand(rng, '0':'9', rand(rng, 18:22)))
        # the span sits mid-buffer (digits after it must not be consumed) and
        # flush against the end (no word may read past the buffer)
        for (pre, post) in ((0, 16), (3, 0), (0, 0))
            prefix = rand(rng, UInt8, pre)
            suffix = UInt8[rand(rng, ['0':'9'; 'a']) for _ in 1:post]
            buf = [prefix; Vector{UInt8}(codeunits(s)); suffix]
            i = pre + 1; j = i + ncodeunits(s) - 1
            okall &= Parsers._decompose(buf, i, j, UInt8('.')) == DecomposeRef._decompose_ref(buf, i, j, UInt8('.'))
        end
    end
    @test okall
    # long-mantissa shapes the SWAR tail exists for
    for s in ("1" * "0"^400, "0." * "9"^400, "1234567890123456789" * "0"^100 * "1", "1" * "0"^30 * "e-30",
              "0." * "0"^25 * "1" * "0"^25)
        buf = Vector{UInt8}(codeunits(s))
        @test Parsers._decompose(buf, 1, length(buf), UInt8('.')) == DecomposeRef._decompose_ref(buf, 1, length(buf), UInt8('.'))
    end
end

@testset "parsefloat64: bounded fast-path equivalence" begin
    rng = MersenneTwister(0x16f10a7)
    function checkvalid(s::String, decimal::UInt8)
        raw = Vector{UInt8}(codeunits(s))
        prefix = rand(rng, UInt8, rand(rng, 0:3))
        buf = [prefix; raw; rand(rng, UInt8, 16)]
        i = length(prefix) + 1
        j = i + length(raw) - 1
        oracle = parse(Float64, decimal == UInt8('.') ? s : replace(s, ',' => '.'))
        v, rc = Parsers.parsefloat64(buf, i, j, decimal)
        @test rc == Parsers.RC_OK && reinterpret(UInt64, v) == reinterpret(UInt64, oracle)
        fast, fastrc, handled = Parsers._float_fast(buf, i, j, decimal)
        @test !handled || (fastrc == Parsers.RC_OK &&
                          reinterpret(UInt64, fast) == reinterpret(UInt64, oracle))
        return nothing
    end
    for decimal in (UInt8('.'), UInt8(',')), len in 1:17, _ in 1:50
        digits = String(rand(rng, '0':'9', len))
        for p in 0:len, sign in ("", "+", "-")
            checkvalid(sign * digits[1:p] * Char(decimal) * digits[p + 1:end], decimal)
        end
        checkvalid("0"^rand(rng, 1:8) * digits, decimal)
    end
    for decimal in (UInt8('.'), UInt8(','))
        for s in ("0", "-0", "+0", ".5", "5.", "000.000", "00000000.000000",
                  "9007199254740991", "9007199254740992", "9007199254740993",
                  "4.9406564584124654e-324", "5e-324", "2.2250738585072014e-308")
            checkvalid(decimal == UInt8('.') ? s : replace(s, '.' => ','), decimal)
        end
        for len in 1:17, _ in 1:1_000
            raw = rand(rng, UInt8, len)
            buf = [raw; rand(rng, UInt8, 16)]
            fast, rc, handled = Parsers._float_fast(buf, 1, len, decimal)
            if handled
                text = String(raw)
                oracle = tryparse(Float64, decimal == UInt8('.') ? text : replace(text, ',' => '.'))
                if rc == Parsers.RC_OK
                    @test oracle !== nothing
                    @test reinterpret(UInt64, fast) == reinterpret(UInt64, oracle::Float64)
                else
                    @test rc in (Parsers.RC_INVALID, Parsers.RC_OVERFLOW,
                                 Parsers.RC_UNDERFLOW)
                end
            end
        end
    end
    # The bounded short-span path needs no readable suffix beyond its
    # inclusive end.
    raw = Vector{UInt8}(codeunits("1.25"))
    for suffixlen in 0:16
        buf = [UInt8[0xaa, 0xbb]; raw; fill(UInt8('x'), suffixlen)]
        @test Parsers._float_fast(buf, 3, 6, UInt8('.')) ==
              (1.25, Parsers.RC_OK, true)
    end
    for s in ("1", "12345678", "1234.5678", "12345678.123456")
        raw = Vector{UInt8}(codeunits(s))
        @test Parsers._float_fast([raw; fill(UInt8('x'), 16)], 1,
                                  length(raw), UInt8('.'))[3]
    end
    for s in ("1..2", "1.2.3", "1e", "1e+", "1x", ".x", "+", "-")
        raw = Vector{UInt8}(codeunits(s))
        @test Parsers._float_fast([raw; fill(UInt8('x'), 16)], 1,
                                  length(raw), UInt8('.')) ==
              (0.0, Parsers.RC_INVALID, true)
    end
    for s in ("9007199254740991", "9007199254740992", "9007199254740993")
        raw = Vector{UInt8}(codeunits(s))
        @test !Parsers._float_fast([raw; fill(UInt8('x'), 16)], 1,
                                   length(raw), UInt8('.'))[3]
    end
    # A decimal in the readable suffix is outside the requested span.
    padded = Vector{UInt8}(codeunits("12.3456789012345"))
    @test Parsers._float_fast(padded, 1, 2, UInt8('.')) ==
          (12.0, Parsers.RC_OK, true)
    w = Parsers._load8(Vector{UInt8}(codeunits("12345678")), 1)
    @test Parsers._rundigits(w, 0) == (UInt64(0), true)
    @test Parsers._rundigits(w, 8) == (UInt64(12_345_678), true)
end


@testset "parsebigfloat: oracle differential (mpfr_strtofr)" begin
    rng = MersenneTwister(29)
    check(s) = begin
        v, rc = Parsers.parsebigfloat(b(s), 1, ncodeunits(s))
        @test rc == Parsers.RC_OK
        o = parse(BigFloat, s)
        @test (isnan(v) && isnan(o)) || (v == o && signbit(v) == signbit(o))
    end
    for prec in (2, 24, 53, 65, 113, 256, 1000)
        setprecision(BigFloat, prec) do
            # pinned adversaries (halfway cases matter at every precision)
            for s in ("0.1", "-0.1", "1.5", "1.75", "1.7500000000000000000001",
                      "2.5", "1e0", "9007199254740993",
                      "0." * "5"^400, "1." * "0"^300 * "1",
                      "3.14159265358979323846264338327950288419716939937510582097",
                      "1e300", "1e-300", "123456789.123456789e-45",
                      "2.2250738585072011e-308", "2.2250738585072014e-308",
                      "4.9406564584124654e-324", "1.7976931348623157e308",
                      "Inf", "-inf", "NaN", "0.0", "-0.0")
                check(s)
            end
            # random decimal strings
            for _ in 1:4_000
                mant = String(rand(rng, '0':'9', rand(rng, 1:60)))
                frac = rand(rng, Bool) ? "." * String(rand(rng, '0':'9', rand(rng, 1:60))) : ""
                ex = rand(rng, Bool) ? "e" * string(rand(rng, -320:320)) : ""
                check((rand(rng, Bool) ? "-" : "") * mant * frac * ex)
            end
            # round-trips of random values at this precision
            for _ in 1:1_000
                x = ldexp(BigFloat(rand(rng, UInt64)) + rand(rng), rand(rng, -200:200))
                rand(rng, Bool) && (x = -x)
                check(string(x))
            end
        end
    end
    # Float64 consistency: at 53 bits the two independent pipelines must agree
    # bit-for-bit on normal-range values (BigFloat has no subnormals)
    setprecision(BigFloat, 53) do
        for _ in 1:20_000
            bits = rand(rng, UInt64)
            x = reinterpret(Float64, bits)
            (isnan(x) || isinf(x) || issubnormal(x) || x == 0) && continue
            s = string(x)
            vb, _ = Parsers.parsebigfloat(b(s), 1, ncodeunits(s))
            vf, _ = Parsers.parsefloat64(b(s), 1, ncodeunits(s))
            @test Float64(vb) === vf
        end
    end
    # a reused workspace must be stateless across values: interleave shapes
    # (positive/negative q, short/long mantissas, specials, invalids) and
    # compare against fresh-workspace parses
    ws = Parsers.BigWork()
    seq = ["0.1", "1e300", "-2.5", "123456789012345678901234567890.5e-40",
           "Inf", "9" ^ 40, "bad", "1e-300", "0.0", "-0.0", "3.14"]
    for _ in 1:3, s in seq
        vw, rcw = Parsers.parsebigfloat(b(s), 1, ncodeunits(s), UInt8('.'), ws)
        vf, rcf = Parsers.parsebigfloat(b(s), 1, ncodeunits(s))
        @test rcw == rcf
        rcw == Parsers.RC_OK && @test (isnan(vw) && isnan(vf)) ||
                                (vw == vf && signbit(vw) == signbit(vf))
    end
    # Automatic workspace leasing is exception-safe. A bad configuration must
    # return the same workspace to the current thread's slot.
    pooled = Parsers._takebigwork()
    Parsers._givebigwork(pooled)
    @test_throws ArgumentError Parsers.parsebigfloat(b("1.0"), 1, 3; prec=1)
    returned = Parsers._takebigwork()
    @test returned === pooled
    Parsers._givebigwork(returned)

    # prove-out range bound is explicit, not silent
    for s in ("1e65535", "1e-65537")
        v, rc = Parsers.parsebigfloat(b(s), 1, ncodeunits(s); prec=65)
        o = setprecision(BigFloat, 65) do
            parse(BigFloat, s)
        end
        @test rc == Parsers.RC_OK && v == o
    end
    @test Parsers.parsebigfloat(b("1e65536"), 1, 7)[2] == Parsers.RC_OVERFLOW
    @test Parsers.parsebigfloat(b("1e-65538"), 1, 8)[2] == Parsers.RC_OVERFLOW
    @test Parsers.parsebigfloat(b("1e100000"), 1, 8)[2] == Parsers.RC_OVERFLOW
    @test Parsers.parsebigfloat(b("1e-100000"), 1, 9)[2] == Parsers.RC_OVERFLOW
    # The gate is based on the full M * 10^q representation. DecParts.exp10
    # only describes its first 19 digits and used to reject this in-range value.
    longfraction = "0." * "1"^65_556
    setprecision(BigFloat, 24) do
        v, rc = Parsers.parsebigfloat(b(longfraction), 1, ncodeunits(longfraction))
        @test rc == Parsers.RC_OK && v == parse(BigFloat, longfraction)
    end
    # A fixed exponent clamp could be cancelled by a long mantissa at the gate,
    # after which exact coefficient collection reconstructed an enormous scale.
    clamptrap = "1"^50_000 * "e-100000000000000000000"
    @test Parsers.parsebigfloat(b(clamptrap), 1, ncodeunits(clamptrap); prec=24)[2] == Parsers.RC_OVERFLOW
    # Zero bypasses scaling and preserves its sign even with a huge exponent.
    negzero = "-0e100000000000000000000"
    nz, rc = Parsers.parsebigfloat(b(negzero), 1, ncodeunits(negzero); prec=65)
    @test rc == Parsers.RC_OK && iszero(nz) && signbit(nz)
    for s in ("", ".", "1..2", "1e", "x")
        @test Parsers.parsebigfloat(b(s), 1, ncodeunits(s))[2] == Parsers.RC_INVALID
    end
end

@testset "setdecimaldigits!: coefficient buffer carries GMP scratch" begin
    L = Base.GMP.Limb
    # __gmpn_set_str accumulates into the destination and can write one limb
    # past the value's significant limbs before normalizing. Measure how far
    # libgmp actually reaches past the significant-limb bound, so this test
    # pins the real platform requirement rather than a guessed constant.
    sentinel = ~zero(L)
    maxover = 0
    for ndig in 1:4_000
        nlimbs = Parsers._limbsfordigits(L, ndig)
        buf = fill(sentinel, nlimbs + 8)
        digits = fill(UInt8(1), ndig)
        GC.@preserve buf digits ccall((:__gmpn_set_str, Base.GMP.libgmp), Clong,
            (Ptr{Base.GMP.Limb}, Ptr{UInt8}, Csize_t, Cint),
            pointer(buf), pointer(digits), ndig, 10)
        touched = findlast(!=(sentinel), buf)
        touched === nothing || (maxover = max(maxover, touched - nlimbs))
    end
    @test maxover <= Parsers._GMP_SETSTR_SCRATCH_LIMBS     # scratch covers it

    # _setdecimaldigits! must size the destination so that scratch write stays
    # inside the allocation. On a buffer sized to only the significant limbs
    # (the previous behavior) libgmp overwrites the limb just past it.
    big = BigInt()
    for ndig in (1819, 1820, 154_015, 156_827)
        digits = fill(UInt8(1), ndig)
        Parsers._setdecimaldigits!(big, digits, ndig)
        @test big.alloc > Parsers._limbsfordigits(L, ndig)
        @test big == parse(BigInt, String(fill(UInt8('1'), ndig)))
    end
end

@testset "BigFloat public package and native conversion paths" begin
    rng = MersenneTwister(21)
    okall = true
    for _ in 1:3_000
        s = string(rand(rng, 0:999)) * "." * String(rand(rng, '0':'9', rand(rng, 1:70))) *
            (rand(rng, Bool) ? "e" * string(rand(rng, -300:300)) : "")
        rand(rng, Bool) && (s = "-" * s)
        okall &= Parsers.parse(BigFloat, s) == parse(BigFloat, s)
        okall &= Parsers.parse(BigFloat, replace(s, "." => ",") ; decimal=',') == parse(BigFloat, s)
    end
    @test okall
    for s in ("1@2", "nan(abc)", "0b101", "0x1.8p1", "1e99999999", "1e-99999999", "-1e99999999",
              "0.0", "-0.0", "1e-70000", "1e70000")
        @test isequal(Parsers.parse(BigFloat, s), parse(BigFloat, s))
    end
    long = "123456789.123456789123456789123456789e-57"
    Parsers.parse(BigFloat, long)
    @test @allocated(Parsers.parse(BigFloat, long)) <= 192
    # concurrent parses never share a workspace
    inputs = [string(rand(rng, 1:999)) * "." * String(rand(rng, '0':'9', 40)) * "e" *
              string(rand(rng, -100:100)) for _ in 1:4_000]
    expected = [parse(BigFloat, s) for s in inputs]
    results = Vector{BigFloat}(undef, length(inputs))
    get(ENV, "PARSERS_REQUIRE_THREADS", "false") == "true" &&
        @test Threads.nthreads() >= 2
    Threads.@threads for k in eachindex(inputs)
        results[k] = Parsers.parse(BigFloat, inputs[k])
    end
    @test results == expected
    # directed rounding follows MPFR on the long path too
    for mode in (Base.MPFR.MPFRRoundUp, Base.MPFR.MPFRRoundDown, Base.MPFR.MPFRRoundToZero,
                 Base.MPFR.MPFRRoundFromZero)
        for s in ("1.1", "-1.1", "123456789.123456789123456789123456789e-57", "-" * "9"^40 * "e-100")
            @test Parsers.parse(BigFloat, s; rounding=mode) ==
                  setrounding(() -> parse(BigFloat, s), BigFloat, convert(RoundingMode, mode))
        end
    end
end
