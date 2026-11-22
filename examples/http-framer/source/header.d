module header;

import std.meta : AliasSeq;
import std.traits : EnumMembers;

/** A byte-sized catalogue of common request and response field names.
 *
 * The source list had 125 declarations. Fourteen names appeared twice, so
 * exact wire-name duplicates are represented once: 111 unique entries.
 */
enum KnownHeader : ubyte
{
    @("A-IM") aIm,
    @("Accept") accept,
    @("Accept-Charset") acceptCharset,
    @("Accept-Datetime") acceptDatetime,
    @("Accept-Encoding") acceptEncoding,
    @("Accept-Language") acceptLanguage,
    @("Access-Control-Request-Method") accessControlRequestMethod,
    @("Access-Control-Request-Headers") accessControlRequestHeaders,
    @("Authorization") authorization,
    @("Cache-Control") cacheControl,
    @("Connection") connection,
    @("Content-Digest") contentDigest,
    @("Content-Encoding") contentEncoding,
    @("Content-Length") contentLength,
    @("Content-MD5") contentMd5,
    @("Content-Type") contentType,
    @("Cookie") cookie,
    @("Date") date,
    @("Expect") expect,
    @("Forwarded") forwarded,
    @("From") from,
    @("Host") host,
    @("HTTP2-Settings") http2Settings,
    @("If-Match") ifMatch,
    @("If-Modified-Since") ifModifiedSince,
    @("If-None-Match") ifNoneMatch,
    @("If-Range") ifRange,
    @("If-Unmodified-Since") ifUnmodifiedSince,
    @("Max-Forwards") maxForwards,
    @("Origin") origin,
    @("Pragma") pragma_,
    @("Prefer") prefer,
    @("Proxy-Authorization") proxyAuthorization,
    @("Range") range,
    @("Referer") referer,
    @("TE") te,
    @("Trailer") trailer,
    @("Transfer-Encoding") transferEncoding,
    @("User-Agent") userAgent,
    @("Upgrade") upgrade,
    @("Via") via,
    @("Warning") warning,
    @("Upgrade-Insecure-Requests") upgradeInsecureRequests,
    @("X-Requested-With") xRequestedWith,
    @("DNT") dnt,
    @("X-Forwarded-For") xForwardedFor,
    @("X-Forwarded-Host") xForwardedHost,
    @("X-Forwarded-Proto") xForwardedProto,
    @("Front-End-Https") frontEndHttps,
    @("X-Http-Method-Override") xHttpMethodOverride,
    @("X-ATT-DeviceId") xAttDeviceid,
    @("X-Wap-Profile") xWapProfile,
    @("Proxy-Connection") proxyConnection,
    @("X-UIDH") xUidh,
    @("X-Csrf-Token") xCsrfToken,
    @("X-Request-ID") xRequestId,
    @("X-Correlation-ID") xCorrelationId,
    @("Correlation-ID") correlationId,
    @("Save-Data") saveData,
    @("Sec-GPC") secGpc,
    @("Accept-CH") acceptCh,
    @("Access-Control-Allow-Origin") accessControlAllowOrigin,
    @("Access-Control-Allow-Credentials") accessControlAllowCredentials,
    @("Access-Control-Expose-Headers") accessControlExposeHeaders,
    @("Access-Control-Max-Age") accessControlMaxAge,
    @("Access-Control-Allow-Methods") accessControlAllowMethods,
    @("Access-Control-Allow-Headers") accessControlAllowHeaders,
    @("Accept-Patch") acceptPatch,
    @("Accept-Ranges") acceptRanges,
    @("Age") age,
    @("Allow") allow,
    @("Alt-Svc") altSvc,
    @("Content-Disposition") contentDisposition,
    @("Content-Language") contentLanguage,
    @("Content-Location") contentLocation,
    @("Content-Range") contentRange,
    @("Delta-Base") deltaBase,
    @("ETag") etag,
    @("Expires") expires,
    @("IM") im,
    @("Last-Modified") lastModified,
    @("Link") link,
    @("Location") location,
    @("P3P") p3p,
    @("Preference-Applied") preferenceApplied,
    @("Proxy-Authenticate") proxyAuthenticate,
    @("Public-Key-Pins") publicKeyPins,
    @("Retry-After") retryAfter,
    @("Server") server,
    @("Set-Cookie") setCookie,
    @("Strict-Transport-Security") strictTransportSecurity,
    @("Tk") tk,
    @("Vary") vary,
    @("WWW-Authenticate") wwwAuthenticate,
    @("X-Frame-Options") xFrameOptions,
    @("Content-Security-Policy") contentSecurityPolicy,
    @("X-Content-Security-Policy") xContentSecurityPolicy,
    @("X-WebKit-CSP") xWebkitCsp,
    @("Expect-CT") expectCt,
    @("NEL") nel,
    @("Permissions-Policy") permissionsPolicy,
    @("Refresh") refresh,
    @("Report-To") reportTo,
    @("Status") status,
    @("Timing-Allow-Origin") timingAllowOrigin,
    @("X-Content-Duration") xContentDuration,
    @("X-Content-Type-Options") xContentTypeOptions,
    @("X-Powered-By") xPoweredBy,
    @("X-Redirect-By") xRedirectBy,
    @("X-UA-Compatible") xUaCompatible,
    @("X-XSS-Protection") xXssProtection,
}

// TODO: we can make the KnownHeader enum a template param so that apps
// can define their own list, optionally forgoing unknown header fields.
enum knownHeaderCount = [EnumMembers!KnownHeader].length;
static assert(knownHeaderCount <= ubyte.max);

/// Obtain the canonical wire spelling directly from a member's string UDA.
string canonicalName(KnownHeader header) @safe pure nothrow @nogc
{
    final switch (header)
    {
        static foreach (memberName; __traits(allMembers, KnownHeader))
        {
        case __traits(getMember, KnownHeader, memberName):
            enum attributes = AliasSeq!(__traits(getAttributes,
                    __traits(getMember, KnownHeader, memberName)));
            static assert(attributes.length == 1);
            static assert(is(typeof(attributes[0]) == string));
            return attributes[0];
        }
    }
}

bool asciiEqualIgnoreCase(RN)(RN lhs,
        scope const(char)[] rhs) @safe pure nothrow @nogc
{
    if (lhs.length != rhs.length)
        return false;
    foreach (i; 0 .. lhs.length)
    {
        immutable left = lhs[i] >= 'A' && lhs[i] <= 'Z'
            ? cast(char) (lhs[i] + ('a' - 'A')) : cast(char) lhs[i];
        immutable right = rhs[i] >= 'A' && rhs[i] <= 'Z'
            ? cast(char) (rhs[i] + ('a' - 'A')) : rhs[i];
        if (left != right)
            return false;
    }
    return true;
}

/** Tagged known-or-arena-relative field name. */
private uint asciiHash(RN)(RN name) @safe pure nothrow @nogc
{
    uint result = 2166136261u;
    foreach (c; name)
    {
        immutable lower = c >= 'A' && c <= 'Z' ? c + ('a' - 'A') : c;
        result = (result ^ lower) * 16777619u;
    }
    return result;
}

private uint canonicalHash(KnownHeader header) @safe pure nothrow @nogc
{
    return asciiHash(cast(const(ubyte)[]) canonicalName(header));
}

private size_t calculateMaximumKnownNameLength() pure nothrow
{
    size_t result;
    foreach (header; [EnumMembers!KnownHeader])
        if (canonicalName(header).length > result)
            result = canonicalName(header).length;
    return result;
}

enum maximumKnownNameLength = calculateMaximumKnownNameLength();
enum maximumArenaLength = uint.max;
enum maximumUnknownNameLength = ushort.max;

/** An arena-relative HTTP field name.  Unknown spellings occupy `offset` and
 * `length` bytes in the owning request arena; known names occupy no arena.
 */
struct HeaderName
{
    private uint offset_;
    private ushort length_;
    // Zero is custom; a known member is its ubyte value plus one.
    private ubyte tag_;
    private ubyte reserved_;

    static HeaderName known(KnownHeader value) @safe pure nothrow @nogc
    {
        HeaderName result;
        result.tag_ = cast(ubyte) (cast(ubyte) value + 1);
        return result;
    }

    static HeaderName unknown(uint offset, ushort length) @safe pure nothrow @nogc
    {
        HeaderName result;
        result.offset_ = offset;
        result.length_ = length;
        return result;
    }

    @property bool isKnown() const @safe pure nothrow @nogc
    {
        return tag_ != 0;
    }

    @property KnownHeader knownHeader() const @safe pure nothrow @nogc
    {
        return cast(KnownHeader) (tag_ - 1);
    }

    @property uint offset() const @safe pure nothrow @nogc
    {
        return offset_;
    }

    @property size_t length() const @safe pure nothrow @nogc
    {
        return isKnown ? canonicalName(knownHeader).length : length_;
    }
}

private ubyte nameByte(scope const HeaderName name, scope const(ubyte)[] storage,
        size_t index) @safe pure nothrow @nogc
{
    return name.isKnown ? cast(ubyte) canonicalName(name.knownHeader)[index]
        : storage[name.offset + index];
}

uint nameHash(scope const HeaderName name, scope const(ubyte)[] storage)
        @safe pure nothrow @nogc
{
    uint result = 2166136261u;
    foreach (i; 0 .. name.length)
    {
        immutable c = nameByte(name, storage, i);
        immutable lower = c >= 'A' && c <= 'Z' ? c + ('a' - 'A') : c;
        result = (result ^ lower) * 16777619u;
    }
    return result;
}

bool namesEqual(scope const HeaderName left, scope const(ubyte)[] leftStorage,
        scope const HeaderName right, scope const(ubyte)[] rightStorage)
        @safe pure nothrow @nogc
{
    if (left.length != right.length)
        return false;
    foreach (i; 0 .. left.length)
    {
        immutable a = nameByte(left, leftStorage, i);
        immutable b = nameByte(right, rightStorage, i);
        immutable lowerA = a >= 'A' && a <= 'Z' ? a + ('a' - 'A') : a;
        immutable lowerB = b >= 'A' && b <= 'Z' ? b + ('a' - 'A') : b;
        if (lowerA != lowerB)
            return false;
    }
    return true;
}

bool namesEqual(RN)(scope const HeaderName left, scope const(ubyte)[] leftStorage,
        RN right)
        @safe pure nothrow @nogc
{
    if (left.length != right.length)
        return false;
    foreach (i; 0 .. left.length)
    {
        immutable a = nameByte(left, leftStorage, i);
        immutable b = right[i];
        immutable lowerA = a >= 'A' && a <= 'Z' ? a + ('a' - 'A') : a;
        immutable lowerB = b >= 'A' && b <= 'Z' ? b + ('a' - 'A') : b;
        if (lowerA != lowerB)
            return false;
    }
    return true;
}

bool findKnown(RN)(RN name, out KnownHeader result)
        @safe pure nothrow @nogc
{
    immutable hash = asciiHash(name);
    switch (name.length)
    {
        static foreach (length; 1 .. maximumKnownNameLength + 1)
        {
        case length:
            static foreach (candidate; [EnumMembers!KnownHeader])
            {
                static if (canonicalName(candidate).length == length)
                {
                    if (hash == canonicalHash(candidate) &&
                            asciiEqualIgnoreCase(name, canonicalName(candidate)))
                    {
                        result = candidate;
                        return true;
                    }
                }
            }
            return false;
        }
    default:
        return false;
    }
}

private bool isTokenString(string name) pure nothrow
{
    if (name.length == 0)
        return false;
    foreach (c; name)
    {
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                (c >= '0' && c <= '9'))
            continue;
        switch (c)
        {
        case '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~':
            continue;
        default:
            return false;
        }
    }
    return true;
}

private bool validKnownHeaders() pure nothrow
{
    foreach (left; [EnumMembers!KnownHeader])
    {
        if (!isTokenString(canonicalName(left)))
            return false;
        size_t matches;
        foreach (right; [EnumMembers!KnownHeader])
        {
            if (asciiEqualIgnoreCase(cast(const(ubyte)[]) canonicalName(left), canonicalName(right)))
                ++matches;
        }
        if (matches != 1)
            return false;
    }
    return true;
}

static assert(validKnownHeaders());

version (unittest)
{
    import unit_threaded;

    @("known and arena-backed unknown names compare and hash equally")
    unittest
    {
        ubyte[] storage = cast(ubyte[]) "hOsT".dup;
        auto unknown = HeaderName.unknown(0, 4);
        HeaderName known = HeaderName.known(KnownHeader.host);
        known.knownHeader.should == KnownHeader.host;
        namesEqual(known, [], unknown, storage).shouldBeTrue;
        nameHash(known, []).shouldEqual(nameHash(unknown, storage));
    }
}

enum AppendResult : ubyte
{
    success, nameLimit, valueLimit,
    byteCapacity, fieldCapacity,
}

void accumulate(AppendResult last, ref AppendResult accum) @safe pure nothrow @nogc {
    if (accum != AppendResult.success)
        return;
    
    accum = last;
}

string toString(AppendResult result) @trusted pure nothrow @nogc
{
    final switch (result) {
        static foreach (memberName; __traits(allMembers, AppendResult)) {
            case __traits(getMember, AppendResult, memberName):
                return memberName;
        }
    }
}

struct HeaderSectionCapacity
{
    size_t maxHeaders;
    size_t maxNameLength;
    size_t maxValueLength;
    size_t maxTotalBytes;
}

enum HeaderStorageError : ubyte
{
    none, capacityNotRepresentable, sizeOverflow, insufficientMemory,
}

struct HeaderStorageSize
{
    size_t bytes;
    HeaderStorageError error;

    @property bool ok() const @safe pure nothrow @nogc
    {
        return error == HeaderStorageError.none;
    }
}

struct HeaderSectionCarveResult
{
    HeaderSection section;
    void[] remainder;
    HeaderStorageError error;

    @property bool ok() const @safe pure nothrow @nogc
    {
        return error == HeaderStorageError.none;
    }
}

bool fitsArenaLength(size_t length) @safe pure nothrow @nogc
{
    return length <= uint.max;
}

bool fitsUnknownNameLength(size_t length) @safe pure nothrow @nogc
{
    return length <= ushort.max;
}

struct HeaderField
{
    HeaderName name;
    uint valueOffset;
    uint valueLength;
}

struct StringRef
{
    uint offset;
    uint length;
}

static assert(HeaderName.sizeof == 8);
static assert(HeaderField.sizeof == 16);

private HeaderStorageSize storageSize(HeaderSectionCapacity capacity,
        size_t alignmentPadding) @safe pure nothrow @nogc
{
    HeaderStorageSize result;
    if (!fitsUnknownNameLength(capacity.maxNameLength) ||
            !fitsArenaLength(capacity.maxValueLength) ||
            !fitsArenaLength(capacity.maxTotalBytes))
    {
        result.error = HeaderStorageError.capacityNotRepresentable;
        return result;
    }
    if (capacity.maxHeaders > size_t.max / HeaderField.sizeof)
    {
        result.error = HeaderStorageError.sizeOverflow;
        return result;
    }
    immutable fieldBytes = capacity.maxHeaders * HeaderField.sizeof;
    if (fieldBytes > size_t.max - alignmentPadding ||
            capacity.maxTotalBytes > size_t.max - alignmentPadding - fieldBytes)
    {
        result.error = HeaderStorageError.sizeOverflow;
        return result;
    }
    result.bytes = alignmentPadding + fieldBytes + capacity.maxTotalBytes;
    return result;
}

/** Worst-case raw memory required for `capacity`, including alignment. */
HeaderStorageSize requiredHeaderStorage(HeaderSectionCapacity capacity)
        @safe pure nothrow @nogc
{
    return storageSize(capacity, HeaderField.alignof - 1);
}

/** Caller-owned request storage. `bytes` holds values and unknown names;
 * `fields` preserves insertion order and duplicates. No member borrows the
 * name or value passed to `append`.
 */
struct HeaderSection
{
    ubyte[] bytes;
    HeaderField[] fields;
    size_t bytesUsed;
    size_t fieldCount;
    size_t maxNameLength;
    size_t maxValueLength;

    void reset() @safe nothrow @nogc
    {
        bytesUsed = 0;
        fieldCount = 0;
    }

    ref const(HeaderField) field(size_t index) return scope const @safe nothrow @nogc
    {
        return fields[index];
    }

    const(ubyte)[] nameBytes(scope const HeaderField field) const @safe nothrow @nogc pure
    {
        return field.name.isKnown
            ? cast(const(ubyte)[]) canonicalName(field.name.knownHeader)
            : bytes[cast(size_t) field.name.offset ..
                cast(size_t) field.name.offset + field.name.length];
    }

    const(char)[] nameText(scope const HeaderField field) const @safe nothrow @nogc pure
    {
        return field.name.isKnown ? canonicalName(field.name.knownHeader)
            : cast(const(char)[]) nameBytes(field);
    }

    const(ubyte)[] valueBytes(scope const HeaderField field) const @safe nothrow @nogc pure
    {
        return bytes[cast(size_t) field.valueOffset ..
            cast(size_t) field.valueOffset + field.valueLength];
    }

    const(char)[] valueText(scope const StringRef str) const @safe nothrow @nogc pure
    {
        return cast(const(char)[]) bytes[cast(size_t) str.offset ..
            cast(size_t) str.offset + str.length];
    }

    AppendResult append(RN)(scope RN value, out StringRef r) @safe nothrow @nogc pure {
        import std.algorithm : copy;

        immutable remaining = bytes.length - bytesUsed;
        if (value.length > remaining)
            return AppendResult.byteCapacity;
        
        r.offset = cast(uint) bytesUsed;
        r.length = cast(uint) value.length;

        // TODO: we can speed this up by doing separate memcpy's
        value.copy(bytes[bytesUsed .. bytesUsed + value.length]);
        bytesUsed += value.length;

        return AppendResult.success;
    }

    AppendResult append(RN, RV)(scope RN name,
            scope RV value) @safe nothrow @nogc
    {
        import std.algorithm : copy;

        if (name.length > maxNameLength)
            return AppendResult.nameLimit;
        if (value.length > maxValueLength)
            return AppendResult.valueLimit;

        KnownHeader known;
        immutable isKnown = findKnown(name, known);

        if (fieldCount == fields.length)
            return AppendResult.fieldCapacity;

        immutable nameBytes = isKnown ? 0 : name.length;
        immutable remaining = bytes.length - bytesUsed;
        if (nameBytes > remaining || value.length > remaining - nameBytes)
            return AppendResult.byteCapacity;

        HeaderField stored;
        if (isKnown)
        {
            stored.name = HeaderName.known(known);
        }
        else
        {
            stored.name = HeaderName.unknown(cast(uint) bytesUsed,
                    cast(ushort) name.length);
            // TODO: we can speed this up by doing separate memcpy's
            name.copy(bytes[bytesUsed .. bytesUsed + name.length]);
            bytesUsed += name.length;
        }

        stored.valueOffset = cast(uint) bytesUsed;
        stored.valueLength = cast(uint) value.length;
        // TODO: we can speed this up by doing separate memcpy's
        value.copy(bytes[bytesUsed .. bytesUsed + value.length]);
        bytesUsed += value.length;
        fields[fieldCount++] = stored;
        return AppendResult.success;
    }
}

/** Carve entry and byte storage from caller-owned raw memory.
 *
 * The returned section and remainder borrow `memory`. The cast from raw bytes
 * to aligned `HeaderField` storage is the only trusted boundary.
 */
HeaderSectionCarveResult carveHeaderSection(return scope void[] memory,
        HeaderSectionCapacity capacity) @trusted nothrow @nogc
{
    HeaderSectionCarveResult result;
    auto checked = storageSize(capacity, 0);
    if (!checked.ok)
    {
        result.error = checked.error;
        return result;
    }

    immutable address = cast(size_t) memory.ptr;
    immutable misalignment = address % HeaderField.alignof;
    immutable padding = misalignment == 0 ? 0 : HeaderField.alignof - misalignment;
    checked = storageSize(capacity, padding);
    if (!checked.ok)
    {
        result.error = checked.error;
        return result;
    }
    if (memory.length < checked.bytes)
    {
        result.error = HeaderStorageError.insufficientMemory;
        return result;
    }

    auto start = cast(ubyte*) memory.ptr;
    auto fieldStart = start + padding;
    auto fields = (cast(HeaderField*) fieldStart)[0 .. capacity.maxHeaders];
    fields[] = HeaderField.init;
    immutable fieldBytes = capacity.maxHeaders * HeaderField.sizeof;
    auto bytes = (fieldStart + fieldBytes)[0 .. capacity.maxTotalBytes];

    result.section = HeaderSection(bytes, fields, 0, 0,
            capacity.maxNameLength, capacity.maxValueLength);
    result.remainder = memory[checked.bytes .. $];
    return result;
}

struct HttpHeaders {
    private HeaderSection* section;
    private size_t offset;

    size_t length() pure const @safe nothrow @nogc {
        return section.fieldCount - offset;
    }

    auto opIndex(size_t index) pure nothrow @safe @nogc scope {
        return HttpHeader(section, index + offset);
    }

    auto empty() pure nothrow @safe @nogc scope {
        return offset >= section.fieldCount;
    }

    auto front() pure nothrow @safe @nogc scope {
        return opIndex(0);
    }

    void popFront() pure nothrow @safe @nogc scope {
        offset++;
    }

    auto opIndex(KnownHeader header) pure nothrow @safe @nogc scope {
        import std.algorithm : find;
        import std.range : empty, front;

        auto candidate = section.fields.find!(f => f.name.knownHeader == header);
        if (candidate.empty)
            return null;

        return cast(const(char)[])section.valueBytes(candidate.front);
    }

    auto opIndex(string name) pure nothrow @safe @nogc scope {
        import std.algorithm : find;
        import std.range : empty, front;
        // TODO: probably suboptimal

        KnownHeader result;
        if (findKnown(name, result)) {
            return opIndex(result);
        }

        auto candidate = section.fields.find!(f => !f.name.isKnown && namesEqual(f.name, section.bytes, name));
        if (candidate.empty)
            return null;

        return cast(const(char)[])section.valueBytes(candidate.front);        
    }
}

struct HttpHeader {
    private HeaderSection* section;
    private size_t index;

    const(char)[] name() pure const @safe nothrow @nogc {
        return section.nameText(section.fields[index]);
    }

    const(char)[] value() pure const @safe nothrow @nogc {
        return cast(const(char)[])section.valueBytes(section.fields[index]);
    }
}
