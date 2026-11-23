#!/usr/bin/env python3
"""Generate the guest/host signature table from Apple's metal-cpp headers (run on macOS).

Every metal-cpp method is one call to NS::Object::sendMessage<Ret>(receiver, selector, args...).
clang's JSON AST gives the instantiated type of that call (the exact ABI signature, desugared) and,
with the private-implementation macros defined, the selector string behind each selector variable.
Struct layouts come from a small native probe program. Output:

  gen/out/signatures.json    every call site: class, method, selector, receiver, types, transport
  runtime/mtlcpp_sigs.h      the table the guest runtime and the host executor share
  gen/out/coverage.md        how the API splits across transports

Usage: poc/mtlcpp/gen/gen.py   (after poc/mtlcpp/setup.sh)
"""
import collections, json, os, re, subprocess, sys, tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
MCPP = os.path.join(ROOT, "metal-cpp")
OUT = os.path.join(HERE, "out")
NAMESPACES = ("NS", "MTL", "MTL4")

TU = """#define NS_PRIVATE_IMPLEMENTATION
#define MTL_PRIVATE_IMPLEMENTATION
#include <Foundation/Foundation.hpp>
#include <Metal/Metal.hpp>
"""


def ast_docs(filt):
    """All top-level JSON documents clang prints for decls whose qualified name contains filt."""
    with tempfile.TemporaryDirectory() as d:
        tu = os.path.join(d, "tu.cpp")
        open(tu, "w").write(TU)
        txt = subprocess.run(
            ["clang++", "-std=c++17", "-fsyntax-only", "-I", MCPP, "-Xclang", "-ast-dump=json",
             "-Xclang", f"-ast-dump-filter={filt}", tu],
            check=True, capture_output=True, text=True).stdout
    dec, i, docs = json.JSONDecoder(), 0, []
    while i < len(txt):
        while i < len(txt) and txt[i] in " \n\r\t":
            i += 1
        if i >= len(txt):
            break
        o, i = dec.raw_decode(txt, i)
        docs.append(o)
    return docs


def walk(n):
    if isinstance(n, dict):
        yield n
        for c in n.get("inner", []) or []:
            yield from walk(c)


def in_metal_cpp(n):
    loc = n.get("loc", {})
    f = loc.get("file") or loc.get("spellingLoc", {}).get("file") or ""
    return not f or f.startswith(MCPP)


# ---- collect declarations ----------------------------------------------------------------------

selectors = {}      # s_k<accessor> -> "selector:string:"
classes = {}        # s_k<Name> -> "Name"
class_ids = {}      # AST id of a C++ class -> qualified name
bases = {}          # qualified class name -> parent class (from NS::Referencing<Self, Parent> and friends)
enums = {}          # qualified enum name -> underlying type (desugared)
records = {}        # qualified struct name -> [(field name, field type)]
calls = []          # one per sendMessage call site

def qualname(stack, name):
    return "::".join([s for s in stack if s] + [name])


def scan(node, stack):
    k = node.get("kind")
    name = node.get("name", "")
    if k == "NamespaceDecl":
        for c in node.get("inner", []) or []:
            scan(c, stack + [name])
        return
    if k == "VarDecl" and name.startswith("s_k"):
        # The initializer says what it is: sel_registerName("x:y:") or objc_lookUpClass("Name").
        refs = [x.get("referencedDecl", {}).get("name") for x in walk(node) if x.get("kind") == "DeclRefExpr"]
        lits = [json.loads(x["value"]) for x in walk(node) if x.get("kind") == "StringLiteral"]
        if lits and "sel_registerName" in refs:
            selectors[name] = lits[0]
        elif lits and "objc_lookUpClass" in refs:
            classes[name] = lits[0]
        return
    if k == "EnumDecl" and name:
        ut = node.get("fixedUnderlyingType", {})
        enums[qualname(stack, name)] = ut.get("desugaredQualType") or ut.get("qualType")
        return
    if k == "CXXRecordDecl" and name and node.get("completeDefinition") and node.get("tagUsed") == "struct":
        class_ids[node["id"]] = qualname(stack, name)
        fields = [(c.get("name", ""), c["type"].get("desugaredQualType") or c["type"]["qualType"])
                  for c in node.get("inner", []) or [] if c.get("kind") == "FieldDecl"]
        if fields:
            records[qualname(stack, name)] = fields
        for c in node.get("inner", []) or []:
            if c.get("kind") in ("CXXRecordDecl", "EnumDecl"):
                scan(c, stack + [name])
        return
    if k == "CXXRecordDecl" and name:
        q = class_ids[node["id"]] = qualname(stack, name)
        for b in node.get("bases", []) or []:
            m = re.match(r"NS::(?:Referencing|Copying|SecureCoding)<[^,]+,\s*([^>]+)>", b["type"].get("desugaredQualType", ""))
            if m and q.split("::")[0] in NAMESPACES:
                bases[q] = m.group(1).strip()
        for c in node.get("inner", []) or []:
            if c.get("kind") in ("CXXRecordDecl", "EnumDecl"):
                scan(c, stack + [name])
        return
    if k == "CXXMethodDecl" and any(c.get("kind") == "CompoundStmt" for c in node.get("inner", []) or []):
        method_calls(node, stack)


def method_calls(m, stack):
    owner = m.get("parentDeclContextId")
    cls = "::".join(stack)
    for c in walk(m):
        if c.get("kind") != "CallExpr":
            continue
        kids = c.get("inner", []) or []
        if not kids:
            continue
        callee = [x for x in walk(kids[0]) if x.get("kind") == "DeclRefExpr"]
        if not callee or callee[0].get("referencedDecl", {}).get("name") not in ("sendMessage", "sendMessageSafe"):
            continue
        ftype = callee[0]["type"].get("desugaredQualType") or callee[0]["type"]["qualType"]
        recv = [x for x in walk(kids[1]) if x.get("kind") in ("CXXThisExpr", "DeclRefExpr")] if len(kids) > 1 else []
        sel = [x for x in walk(kids[2]) if x.get("kind") == "DeclRefExpr"] if len(kids) > 2 else []
        rk = "?"
        ref = recv[0].get("referencedDecl", {}) if recv else {}
        if recv and recv[0]["kind"] == "CXXThisExpr":
            rk = "instance"
        elif ref.get("kind") == "ParmVarDecl":
            rk = "instance"  # NS::Object's static helpers take the receiver as a parameter
        elif recv:
            rk = "class:" + ref.get("name", "")
        calls.append({
            "method": m["name"],
            "owner": owner,
            "file": os.path.basename(m.get("loc", {}).get("file") or ""),
            "selvar": sel[0].get("referencedDecl", {}).get("name") if sel else None,
            "receiver": rk,
            "safe": callee[0]["referencedDecl"]["name"] == "sendMessageSafe",
            "ftype": ftype,
        })


def split_args(s):
    out, depth, cur = [], 0, ""
    for ch in s:
        if ch in "(<[":
            depth += 1
        elif ch in ")>]":
            depth -= 1
        if ch == "," and depth == 0:
            out.append(cur.strip())
            cur = ""
        else:
            cur += ch
    if cur.strip():
        out.append(cur.strip())
    return out


def parse_ftype(ft):
    """'R (const void *, SEL, A, B)' -> (R, [A, B]); handles block and function-pointer returns."""
    depth = 0
    for i in range(len(ft) - 1, -1, -1):
        if ft[i] == ")":
            depth += 1
        elif ft[i] == "(":
            depth -= 1
            if depth == 0:
                ret, args = ft[:i].strip(), split_args(ft[i + 1:-1])
                return ret, args[2:]
    raise ValueError(ft)


# ---- type kinds --------------------------------------------------------------------------------

INTS = {"bool": ("B", 1), "char": ("c", 1), "signed char": ("c", 1), "unsigned char": ("C", 1),
        "short": ("s", 2), "unsigned short": ("S", 2), "int": ("i", 4), "unsigned int": ("I", 4),
        "long": ("q", 8), "unsigned long": ("Q", 8), "long long": ("q", 8), "unsigned long long": ("Q", 8),
        "unsigned short int": ("S", 2)}


def strip_cv(t):
    t = re.sub(r"\b(const|volatile)\b", "", t)
    return re.sub(r"\s+", " ", t).strip()


def base_record(t):
    t = strip_cv(t)
    t = re.sub(r"^(struct|enum|class) ", "", t)
    return t


def kind(t):
    """Encode a C++ type as a short kind: ObjC-encoding letters, '{Name}' structs, '?' blocks."""
    t0 = strip_cv(t)
    if t0 == "void":
        return "v"
    if t0 in INTS:
        return INTS[t0][0]
    if t0 == "float":
        return "f"
    if t0 == "double":
        return "d"
    if "(^)" in t0:
        return "?"
    if "(*)" in t0:
        return "^fn"
    if t0 in ("SEL", "struct objc_selector *", "objc_selector *"):
        return ":"
    if t0.endswith("**") or re.search(r"\*\s*\*$", t0):
        if not re.match(r"^(NS|MTL|MTL4|CA|MTLFX)::", base_record(t0)):
            return "^^"
        # `const X *const *` is an array the method reads; `X **` and `X *const *` (Autoreleased...)
        # are an out-parameter it writes one object through.
        return "[@" if re.match(r"^\s*const\b", t) else "^@"
    if t0.endswith("[]") or "[" in t0:
        return "[]"
    if t0.endswith("*"):
        b = base_record(t0[:-1])
        if b in ("char",):
            return "*"
        if b == "void":
            return "^v"
        if re.match(r"^(NS|MTL|MTL4|CA|MTLFX)::", b) and b not in records and b not in enums:
            return "@"
        if b in INTS or b in ("float", "double") or b in records or b in enums:
            return "^" + kind(b)
        if b.startswith("struct objc_") or b in ("objc_object", "struct objc_object"):
            return "@"
        if re.match(r"^(struct )?(__|dispatch_|CG)", b):
            return "^opaque"
        return "^?" + b
    b = base_record(t0)
    if b in enums:
        return kind(enums[b])
    if b in records:
        return "{" + b + "}"
    return "!" + t0


def block_params(t):
    """'void (^)(MTL::CommandBuffer *, unsigned long long)' -> [('@', 'MTL::CommandBuffer'), ('Q', '')],
    or None when a parameter is something a host-to-guest callback cannot carry (pointers, floats)."""
    t0 = strip_cv(t)
    i = t0.find("(^)")
    if i < 0 or not t0.startswith("void"):
        return None
    inner = t0[i + 3:].strip()
    if not (inner.startswith("(") and inner.endswith(")")):
        return None
    out = []
    for a in split_args(inner[1:-1]):
        if strip_cv(a) in ("", "void"):
            continue
        k = kind(a)
        if k == "@":
            out.append(("@", base_record(strip_cv(a)[:-1])))
        elif k in ("B", "c", "C", "s", "S", "i", "I", "q", "Q"):
            out.append(("Q", ""))  # integers travel as one 64-bit word
        else:
            return None
    return out if len(out) <= 4 else None


# ---- transport classification ------------------------------------------------------------------

HOT_PIPELINED = {
    "commandBuffer", "commandBufferWithUnretainedReferences", "commandBufferWithDescriptor:",
    "computeCommandEncoder", "computeCommandEncoderWithDispatchType:", "computeCommandEncoderWithDescriptor:",
    "blitCommandEncoder", "blitCommandEncoderWithDescriptor:",
    # Like a command buffer, these return nil only when the host is out of memory (MLX makes a
    # fence per command buffer; waiting for each was 19 round trips per token).
    "newFence", "newEvent", "newSharedEvent",
}
SPECIAL_SELECTORS = {
    # memory semantics: blobs and the shared-memory window
    "newBufferWithLength:options:", "newBufferWithBytes:length:options:",
    "newBufferWithBytesNoCopy:length:options:deallocator:", "contents", "didModifyRange:",
    "replaceRegion:mipmapLevel:withBytes:bytesPerRow:",
    "replaceRegion:mipmapLevel:slice:withBytes:bytesPerRow:bytesPerImage:",
    "getBytes:bytesPerRow:fromRegion:mipmapLevel:",
    "getBytes:bytesPerRow:bytesPerImage:fromRegion:mipmapLevel:slice:",
    "setBytes:length:atIndex:", "newTextureWithDescriptor:offset:bytesPerRow:",
    # object lifetime is tracked guest-side as well
    "retain", "release", "autorelease", "retainCount", "alloc", "init", "dealloc",
}
BASE_METHODS = [  # (class, selector, ret kind, C++ return type, is_class)
    ("NS::Object", "alloc", "@", "NS::Object *", True),
    ("NS::Object", "init", "@", "NS::Object *", False),
    ("NS::Object", "retain", "@", "NS::Object *", False),
    ("NS::Object", "release", "v", "void", False),
    ("NS::Object", "autorelease", "@", "NS::Object *", False),
    ("NS::Object", "retainCount", "Q", "unsigned long", False),
    ("NS::Object", "copy", "@", "NS::Object *", False),
]
# metal-cpp's template accessors have no instantiated call in the AST either (NS::Array::object<T>,
# NS::Dictionary::object<T>, NS::Enumerator<T>); their signatures do not depend on T.
TEMPLATE_METHODS = [  # (class, selector, ret kind, arg kinds, C++ return class)
    ("NS::Array", "objectAtIndex:", "@", ["Q"], "NS::Object"),
    ("NS::Dictionary", "objectForKey:", "@", ["@"], "NS::Object"),
    ("NS::Dictionary", "keyEnumerator", "@", [], "NS::Enumerator<NS::Object>"),
    ("NS::Enumerator<NS::Object>", "nextObject", "@", [], "NS::Object"),
    ("NS::Enumerator<NS::Object>", "allObjects", "@", [], "NS::Array"),
]
UNSUPPORTED_WORDS = ("Drawable", "drawable", "IOSurface", "iosurface", "Layer", "present")


def classify(sel, ret, args):
    if sel in SPECIAL_SELECTORS:
        return "special"
    if any(w in sel for w in UNSUPPORTED_WORDS):
        return "unsupported"
    kinds = [ret] + args
    if any(k == "?" for k in args):
        return "special"          # blocks: host-to-guest callbacks
    if any(k in ("^v", "^fn", "^^", "[]", "^opaque") or k.startswith("^?") or k.startswith("!") for k in kinds):
        return "special"          # raw memory, arrays, opaque handles: per-selector marshaling
    if ret == "*":
        return "sync"             # C string comes back by value
    if ret == "v":
        return "async"
    if ret == "@" and sel in HOT_PIPELINED:
        return "pipelined"
    return "sync"


# ---- struct layouts (native probe) ---------------------------------------------------------------

def probe_layouts(names):
    src = TU + "#include <cstdio>\n#include <cstddef>\nint main() {\n"
    for n in names:
        src += f'    std::printf("%s %zu %zu\\n", "{n}", sizeof({n}), alignof({n}));\n'
    src += "}\n"
    with tempfile.TemporaryDirectory() as d:
        open(os.path.join(d, "p.cpp"), "w").write(src)
        r = subprocess.run(["clang++", "-std=c++17", "-I", MCPP, "-o", os.path.join(d, "p"), os.path.join(d, "p.cpp"),
                            "-framework", "Foundation", "-framework", "Metal"], capture_output=True, text=True)
        if r.returncode:
            sys.exit("layout probe failed:\n" + r.stderr[-3000:])
        out = subprocess.run([os.path.join(d, "p")], check=True, capture_output=True, text=True).stdout
    lay = {}
    for line in out.splitlines():
        n, s, a = line.rsplit(" ", 2)
        lay[n] = (int(s), int(a))
    return lay


# metal-cpp's exported constants (_MTL_PRIVATE_DEF_CONST(type, symbol) and friends): error domains,
# user-info keys, counter names, notification names (all NSString*), and two integers.
CONST_RE = re.compile(r"_(MTL|NS|CA)_PRIVATE_DEF_(CONST|STR|WEAK_CONST)\(\s*([^,()]+?)\s*,\s*(\w+)\s*\)")


def collect_constants():
    found = {}
    for root, _, files in os.walk(MCPP):
        for f in files:
            if not f.endswith(".hpp"):
                continue
            for m in CONST_RE.finditer(open(os.path.join(root, f)).read()):
                prefix, how, typ, sym = m.groups()
                if typ == "type":  # the macro's own definition
                    continue
                found[prefix + sym] = {"prefix": prefix, "symbol": sym, "weak": how == "WEAK_CONST"}
    # Object or integer, and the integer's value, as the native build sees them.
    src = TU + "#include <cstdio>\n#include <type_traits>\nint main() {\n"
    for c, info in sorted(found.items()):
        q = f'{info["prefix"]}::{info["symbol"]}'
        src += (f'    if (std::is_pointer<std::remove_cv_t<decltype({q})>>::value) std::printf("{c} object\\n");\n'
                f'    else std::printf("{c} %lld\\n", (long long)(intptr_t){q});\n')
    src += "}\n"
    with tempfile.TemporaryDirectory() as d:
        open(os.path.join(d, "c.cpp"), "w").write(src)
        r = subprocess.run(["clang++", "-std=c++17", "-I", MCPP, "-o", os.path.join(d, "c"), os.path.join(d, "c.cpp"),
                            "-framework", "Foundation", "-framework", "Metal", "-framework", "QuartzCore"], capture_output=True, text=True)
        if r.returncode:
            sys.exit("constant probe failed:\n" + r.stderr[-3000:])
        out = subprocess.run([os.path.join(d, "c")], check=True, capture_output=True, text=True).stdout
    for line in out.splitlines():
        c, v = line.split(" ", 1)
        found[c]["object"] = v == "object"
        found[c]["value"] = None if v == "object" else int(v)
    return found


# Pointer arguments that are arrays: object arrays ([@) and the value arrays beside them (offsets,
# strides, LOD clamps). Their length is a count argument or an NSRange argument, by selector piece.
ARRAY_ELEM = {"[@": (8, 1), "^Q": (8, 0), "^q": (8, 0), "^f": (4, 0)}


def array_rules(entries):
    rules = {}
    for e in entries:
        pieces = e["selector"].split(":")[:-1]
        count = next((i for i, pc in enumerate(pieces) if pc == "count" or pc.endswith("Count")), None)
        rng = next((i for i, pc in enumerate(pieces) if pc in ("withRange", "withBufferRange")), None)
        if count is None and rng is None:
            continue
        for i, k in enumerate(e["args"]):
            if k not in ARRAY_ELEM or (k != "[@" and "[@" not in e["args"]):
                continue
            size, objects = ARRAY_ELEM[k]
            rule = ("MTLCPP_LEN_COUNT", count) if count is not None else ("MTLCPP_LEN_RANGE", rng)
            val = (e["selector"], i, rule[0], rule[1], size, objects)
            assert rules.get((e["selector"], i), val) == val, f"array rule differs by class: {e['selector']}"
            rules[(e["selector"], i)] = val
    return [rules[k] for k in sorted(rules)]


def write_arrays(entries):
    lines = ["// Generated by poc/mtlcpp/gen/gen.py from Apple's metal-cpp. Do not edit.",
             "// Array arguments, as mtlcpp_mem_rule rows: selector, pointer argument, 0 (read), rule,",
             "// count or NSRange argument, element size, 1 for an array of objects (sent as handles)."]
    for sel, i, rule, a, size, objects in array_rules(entries):
        lines.append(f'    {{"{sel}", {i}, 0, {rule}, {a}, {size}, {objects}}},')
    open(os.path.join(ROOT, "runtime", "mtlcpp_arrays.inc"), "w").write("\n".join(lines) + "\n")


def out_params(entries):
    """(selector, argument) pairs where the method writes back one object (NSError**, reflection)."""
    return sorted({(e["selector"], i) for e in entries for i, k in enumerate(e["args"])
                   if k == "^@" and "countByEnumerating" not in e["selector"]})


def write_constants(consts):
    lines = ["// Generated by poc/mtlcpp/gen/gen.py from Apple's metal-cpp. Do not edit.",
             "// metal-cpp's exported constants. Objects are proxies the host resolves on first use (by",
             "// name, from the allowlist); integers have their native values. The weak ones are looked up",
             "// with dlsym by metal-cpp itself and stay null in the guest.", ""]
    for c, info in sorted(consts.items()):
        if info["weak"]:
            continue
        if info["object"]:
            lines.append(f"MTLCPP_OBJECT_CONSTANT({c})")
        else:
            lines.append(f"MTLCPP_INT_CONSTANT({c}, {info['value']})")
    open(os.path.join(ROOT, "runtime", "mtlcpp_consts.inc"), "w").write("\n".join(lines) + "\n")


def flatten(name, seen=()):
    out = []
    for _, t in records.get(name, []):
        k = kind(t)
        if k.startswith("{"):
            out += flatten(k[1:-1])
        else:
            out.append(k)
    return out


def main():
    for ns in NAMESPACES:
        for doc in ast_docs(ns + "::"):
            if in_metal_cpp(doc):
                scan(doc, [] if doc.get("kind") == "NamespaceDecl" else [ns])
    os.makedirs(OUT, exist_ok=True)

    seen, entries, unresolved = set(), [], 0
    for c in calls:
        sel = selectors.get(c["selvar"])
        if not sel:
            unresolved += 1
            continue
        ret, args = parse_ftype(c["ftype"])
        e = {"selector": sel, "class": class_ids.get(c["owner"], "?"), "method": c["method"],
             "file": c["file"], "receiver": c["receiver"],
             "ret": kind(ret), "args": [kind(a) for a in args], "ret_type": ret, "arg_types": args}
        if c["receiver"].startswith("class:"):
            e["receiver"] = "class:" + classes.get(c["receiver"][6:], c["receiver"][6:])
        e["transport"] = classify(sel, e["ret"], e["args"])
        e["ret_cls"] = base_record(ret.rstrip("* ")) if e["ret"] == "@" else ""
        e["blocks"] = {i: block_params(a) for i, a in enumerate(args) if e["args"][i] == "?"}
        key = (e["class"], sel, e["receiver"].startswith("class:"))
        if key in seen:
            continue
        seen.add(key)
        entries.append(e)

    # Methods of metal-cpp's base templates (NS::Object::alloc/init, NS::Referencing::retain...) have
    # no instantiated call in the AST; their signatures are fixed by the Objective-C runtime.
    for cls, sel, ret, rc, is_class in BASE_METHODS:
        if any(e["class"] == cls and e["selector"] == sel for e in entries):
            continue
        entries.append({"selector": sel, "class": cls, "method": sel, "file": "NSObject.hpp",
                        "receiver": "class:NSObject" if is_class else "instance", "ret": ret, "args": [],
                        "ret_type": rc, "arg_types": [], "transport": classify(sel, ret, []), "ret_cls": ""})

    for cls, sel, ret, args, rcls in TEMPLATE_METHODS:
        if any(e["class"] == cls and e["selector"] == sel for e in entries):
            continue
        entries.append({"selector": sel, "class": cls, "method": sel, "file": "template", "receiver": "instance",
                        "ret": ret, "args": args, "ret_type": rcls + " *", "arg_types": [],
                        "transport": classify(sel, ret, args), "ret_cls": rcls})

    structs = sorted({k[1:-1] for e in entries for k in [e["ret"]] + e["args"] if k.startswith("{")})
    lay = probe_layouts(structs)
    struct_info = {}
    for s in structs:
        flat = flatten(s)
        hfa = len(flat) <= 4 and len(set(flat)) == 1 and flat[0] in ("f", "d")
        struct_info[s] = {"size": lay[s][0], "align": lay[s][1], "fields": flat, "hfa": flat[0] if hfa else None}

    by_sel = collections.defaultdict(set)
    for e in entries:
        by_sel[e["selector"]].add((e["ret"], tuple(e["args"])))
    unknown_class = sum(1 for e in entries if e["class"] == "?")
    print("entries without a class:", unknown_class)
    conflicts = {s: sorted(map(str, v)) for s, v in by_sel.items() if len(v) > 1}

    json.dump({"metal_cpp": subprocess.run(["git", "-C", MCPP, "rev-parse", "--short", "HEAD"],
                                           capture_output=True, text=True).stdout.strip(),
               "entries": entries, "structs": struct_info, "selector_conflicts": conflicts},
              open(os.path.join(OUT, "signatures.json"), "w"), indent=1)
    consts = collect_constants()
    write_header(entries, struct_info)
    write_constants(consts)
    write_arrays(entries)
    write_allowlist(entries, consts)
    write_report(entries, struct_info, conflicts, unresolved)


def write_header(entries, structs):
    names = sorted(structs)
    sid = {n: i for i, n in enumerate(names)}

    def enc(k):
        return f"{{{sid[k[1:-1]]}}}" if k.startswith("{") else k

    lines = ["// Generated by poc/mtlcpp/gen/gen.py from Apple's metal-cpp. Do not edit.",
             "// Kinds: ObjC type-encoding letters (v B c C s S i I q Q f d @ : *), {n} = struct n,",
             "// ^@ = object out-parameter, ? = block, anything else is marshaled per selector.",
             "#pragma once", "#include <stdint.h>", "",
             "typedef struct { const char* name; uint16_t size, align; const char* fields; char hfa; } mtlcpp_struct;",
             "typedef struct { const char* cls; const char* selector; const char* ret; const char* args; uint8_t transport; uint8_t is_class; const char* ret_cls; } mtlcpp_sig;",
             "typedef struct { const char* cls; const char* parent; } mtlcpp_base;",
             "enum { MTLCPP_ASYNC, MTLCPP_PIPELINED, MTLCPP_SYNC, MTLCPP_SPECIAL, MTLCPP_UNSUPPORTED };", "",
             f"static const mtlcpp_struct mtlcpp_structs[{len(names)}] = {{"]
    for n in names:
        s = structs[n]
        lines.append(f'    {{"{n}", {s["size"]}, {s["align"]}, "{"".join(s["fields"])}", \'{s["hfa"] or "0"}\'}},')
    lines += ["};", "", f"static const mtlcpp_sig mtlcpp_sigs[{len(entries)}] = {{"]
    tmap = {"async": "MTLCPP_ASYNC", "pipelined": "MTLCPP_PIPELINED", "sync": "MTLCPP_SYNC",
            "special": "MTLCPP_SPECIAL", "unsupported": "MTLCPP_UNSUPPORTED"}
    for e in sorted(entries, key=lambda e: (e["class"], e["selector"], e["receiver"])):
        args = " ".join(enc(a) for a in e["args"])
        lines.append(f'    {{"{e["class"]}", "{e["selector"]}", "{enc(e["ret"])}", "{args}", {tmap[e["transport"]]}, '
                     f'{1 if e["receiver"].startswith("class:") else 0}, "{e["ret_cls"]}"}},')
    lines.append("};")
    lines += ["", f"static const mtlcpp_base mtlcpp_bases[{len(bases)}] = {{"]
    lines += [f'    {{"{c}", "{p}"}},' for c, p in sorted(bases.items())]
    lines.append("};")
    blocks = block_rows(entries)
    lines += ["", "// Blocks a method takes, for host-to-guest callbacks: parameter kinds (@ object, Q integer word)",
              "// and the class of each object parameter. once: the block is called a single time.",
              "typedef struct { const char* cls; const char* selector; uint8_t arg; const char* kinds; const char* classes; uint8_t once; } mtlcpp_block;",
              f"static const mtlcpp_block mtlcpp_blocks[{len(blocks)}] = {{"]
    lines += [f'    {{"{b["class"]}", "{b["selector"]}", {b["arg"]}, "{b["kinds"]}", "{b["classes"]}", {b["once"]}}},' for b in blocks]
    lines.append("};")
    open(os.path.join(ROOT, "runtime", "mtlcpp_sigs.h"), "w").write("\n".join(lines) + "\n")


def block_rows(entries):
    rows = []
    for e in sorted(entries, key=lambda e: (e["class"], e["selector"])):
        for i, params in sorted(e.get("blocks", {}).items()):
            if params is None:
                continue
            rows.append({"class": e["class"], "selector": e["selector"], "arg": i,
                         "kinds": "".join(k for k, _ in params), "classes": ",".join(c for _, c in params),
                         "once": 0 if e["selector"] == "addLogHandler:" else 1})
    return rows


# The host only runs messages on this list (host/Sources/MsgExec/mtlcpp_allowlist.inc). Anything
# that reaches host files, processes, Mach ports or IOSurface stays off it.
DENY_WORDS = ("url", "file", "path", "bundle", "iosurface", "drawable", "present", "sharedeventhandle",
              "newsharedeventwithhandle", "setowner", "serialize", "machport", "environment", "newio")
DENY_CLASSES = ("NS::Bundle", "NS::ProcessInfo", "NS::NotificationCenter", "NS::URL", "NS::Condition", "NS::Notification",
                "NS::AutoreleasePool")
# Lifetime belongs to the guest runtime's handle table (__mtlcpp_drop), so a guest never names these: a raw
# release or autorelease is a use-after-free in the executor. hash and description print host addresses;
# newDefaultLibrary reads the executor's bundle and newSharedTextureHandle hands out a Mach port.
DENY_SELECTORS = {"retain", "release", "autorelease", "retainCount", "dealloc", "hash", "description",
                  "debugDescription", "newDefaultLibrary", "newSharedTextureHandle",
                  # A macro value reaches the compiler front end's command line (-include <file>).
                  "setPreprocessorMacros:"}

# Release Metal keeps CPU-side tables for these and writes or reads them at whatever index, offset or range a
# guest passes (function tables, indirect command buffers, view pools, rate maps' parameter data, counter
# sample buffers). MLX and this repo's tests use none of them, so they stay off the list.
DENY_FAMILY_WORDS = ("functiontable", "indirectcommand", "rasterizationrate", "viewpool", "resourceview", "counter",
                     # MTLResourceID is a number Metal dereferences (a sampler's reads ID x 32 as an address),
                     # and the getters hand host addresses out.
                     "resourceid")
DENY_CLASS_PREFIXES = ("MTL::IndirectCommand", "MTL::IndirectCompute", "MTL::IndirectRender", "MTL::VisibleFunctionTable",
                       "MTL::IntersectionFunctionTable", "MTL::TextureViewPool", "MTL::ResourceViewPool",
                       "MTL::RasterizationRate", "MTL::CounterSampleBuffer", "MTL4::CounterHeap")

# An NSArray argument is checked element by element, so only arrays whose element type is known are taken:
# MLX links functions into its pipelines (MTLLinkedFunctions). Every other NSArray parameter is left off.
TYPED_ARRAYS = {("MTLLinkedFunctions", "setFunctions:"): "MTLFunction",
                ("MTLLinkedFunctions", "setPrivateFunctions:"): "MTLFunction",
                ("MTLLinkedFunctions", "setBinaryFunctions:"): "MTLFunction"}

# Fixed-size descriptor arrays and their sizes: Metal indexes them without checking, so the host refuses an
# index at or past the size (written to the allowlist as kDescriptorArrays).
DESCRIPTOR_ARRAYS = {
    "MTLRenderPassColorAttachmentDescriptorArray": 8, "MTLRenderPipelineColorAttachmentDescriptorArray": 8,
    "MTL4RenderPipelineColorAttachmentDescriptorArray": 8, "MTLTileRenderPipelineColorAttachmentDescriptorArray": 8,
    "MTLRenderPassSampleBufferAttachmentDescriptorArray": 4, "MTLComputePassSampleBufferAttachmentDescriptorArray": 4,
    "MTLBlitPassSampleBufferAttachmentDescriptorArray": 4, "MTLResourceStatePassSampleBufferAttachmentDescriptorArray": 4,
    "MTLAccelerationStructurePassSampleBufferAttachmentDescriptorArray": 4,
    "MTLVertexAttributeDescriptorArray": 31, "MTLVertexBufferLayoutDescriptorArray": 31,
    "MTLAttributeDescriptorArray": 31, "MTLBufferLayoutDescriptorArray": 31, "MTLPipelineBufferDescriptorArray": 31,
}

# Index, offset and range arguments the host checks itself in MsgExec.m, beyond the argument-table rule
# (encoders, argument tables, argument encoders: keywords ending in Index, and withRange:).
HOST_CHECKED = {("MTLFunctionConstantValues", "setConstantValue:type:atIndex:", 2),
                ("MTLFunctionConstantValues", "setConstantValues:type:withRange:", 2),
                ("MTLFunction", "newArgumentEncoderWithBufferIndex:", 0),
                ("MTLFunction", "newArgumentEncoderWithBufferIndex:reflection:", 0),
                ("MTLArgumentEncoder", "setArgumentBuffer:offset:", 1),
                ("MTLArgumentEncoder", "setArgumentBuffer:startOffset:arrayElement:", 1),
                ("MTLArgumentEncoder", "setArgumentBuffer:startOffset:arrayElement:", 2)}
for _o in DESCRIPTOR_ARRAYS:
    HOST_CHECKED |= {(_o, "objectAtIndexedSubscript:", 0), (_o, "setObject:atIndexedSubscript:", 1)}

# Reviewed: unchecked on purpose.
#  - On an encoder or argument table, an offset or a byte range is a value the GPU uses (where a binding, copy
#    or fill starts; an argument encoder writes it into the argument buffer as an address):
#    out of range, the GPU faults inside the executor's own mappings, which the process boundary allows.
#  - Foundation range-checks its own containers and raises, which MsgExec catches.
FOUNDATION_CHECKED = {("NSArray", "objectAtIndex:"), ("NSString", "characterAtIndex:")}
SLOT_WORDS = ("index", "range", "offset", "location", "element")
INTEGER_KINDS = ("Q", "q", "I", "i", "L", "l", "S", "s", "C", "c")


def unchecked_slot_args(owner, sel, args):
    """The index, offset or range arguments of (owner, sel) that nothing checks: neither the host's
    argument-table rule, nor a HOST_CHECKED rule, nor a reviewed exemption. The allowlist leaves out any
    method that has one, so a new metal-cpp method of this shape is denied until someone reviews it."""
    out = []
    table = re.search(r"(CommandEncoder|^MTL4ArgumentTable|^MTLArgumentEncoder)$", owner)
    for i, (kw, k) in enumerate(zip(sel.split(":")[:-1], args)):
        if not any(w in kw.lower() for w in SLOT_WORDS):
            continue
        if k not in INTEGER_KINDS and not k.startswith("{"):
            continue
        if table and ((i > 0 and k in INTEGER_KINDS and kw.lower().endswith("index")) or kw == "withRange"):
            continue
        if (owner, sel, i) in HOST_CHECKED or (owner, sel) in FOUNDATION_CHECKED:
            continue
        # A binding's or a copy's offset on an encoder or argument table is a value the GPU uses. Not
        # setArgumentBuffer's: that is where the argument encoder itself writes, on the CPU (HOST_CHECKED).
        if table and not sel.startswith("setArgumentBuffer") and (kw.lower().endswith("offset") or kw == "range"):
            continue
        out.append(kw)
    return out


def objc_name(cxx):
    cxx = re.sub(r"<.*>$", "", cxx)  # NS::Enumerator<NS::Object> -> NSEnumerator
    ns, _, rest = cxx.partition("::")
    return ns + rest if ns in ("MTL", "MTL4", "NS", "CA", "MTLFX") else cxx


def expected_type(kind, cxx):
    """The class or protocol a host must see for one object argument (kind @, or [@ for an object array's
    elements), by its metal-cpp type: MTL::X and MTL4::X give the ObjC name, which the host resolves as a
    protocol or a class; NS::Object (and id) accept any object. Non-object arguments give "". A type this
    rule doesn't know stops the generator, so nothing is let through by accident."""
    if kind not in ("@", "[@"):
        return ""
    base = re.sub(r"<.*>", "", re.sub(r"\bconst\b", "", cxx)).replace("*", "").strip()
    if base in ("NS::Object", "id"):
        return "*"
    if re.match(r"^(MTL|MTL4|NS|CA|MTLFX)::\w+$", base):
        return objc_name(base)
    raise SystemExit(f"gen.py: object parameter type not mapped: {cxx!r}")


def write_allowlist(entries, consts):
    host = os.path.join(os.path.dirname(os.path.dirname(ROOT)), "host", "Sources", "MsgExec", "mtlcpp_allowlist.inc")
    rows, denied, unchecked = set(), 0, []
    for e in entries:
        cls = e["class"]
        if not re.match(r"^(MTL|MTL4|NS)::", cls) or cls.startswith("NS::Referencing") or cls.startswith("NS::Copying"):
            continue
        sel_l = e["selector"].lower()
        if cls in DENY_CLASSES or cls.startswith("MTL::IO") or cls.startswith("MTL4::IO") or \
                cls.startswith(DENY_CLASS_PREFIXES) or any(w in sel_l for w in DENY_WORDS + DENY_FAMILY_WORDS) or \
                "MTL::ResourceID" in " ".join(e["arg_types"]) + " " + e.get("ret_type", "") or \
                e["selector"] in DENY_SELECTORS or e["transport"] == "unsupported":
            denied += 1
            continue
        owner = objc_name(cls)
        expected = [expected_type(k, a) for k, a in zip(e["args"], e["arg_types"])]
        if "NSArray" in expected:
            if (owner, e["selector"]) not in TYPED_ARRAYS:
                denied += 1
                continue
            expected = [f"NSArray<{TYPED_ARRAYS[(owner, e['selector'])]}>" if x == "NSArray" else x for x in expected]
        slots = unchecked_slot_args(owner, e["selector"], e["args"])
        if slots:
            unchecked.append(f"{owner} {e['selector']} ({', '.join(slots)})")
            denied += 1
            continue
        rows.add((owner, e["selector"], 1 if e["receiver"].startswith("class:") else 0, ",".join(expected)))
    lookup = sorted({v for v in classes.values()} - {objc_name(c) for c in DENY_CLASSES})
    seen = {}
    for o, sel, c, a in rows:  # one expectation per (owner, selector, receiver kind)
        assert seen.setdefault((o, sel, c), a) == a, f"argument types differ for {o} {sel}: {seen[(o, sel, c)]!r} vs {a!r}"
    allowed_pairs = {(o, sel) for o, sel, _, _ in rows}
    host_blocks = {}
    for b in block_rows(entries):
        if (objc_name(b["class"]), b["selector"]) not in allowed_pairs:
            continue
        key = (b["selector"], b["arg"])
        val = (b["kinds"], b["once"])
        assert host_blocks.get(key, val) == val, f"block shape differs by class: {key}"
        host_blocks[key] = val
    lines = ["// Generated by poc/mtlcpp/gen/gen.py from Apple's metal-cpp. Do not edit.",
             "// The (class or protocol, selector) pairs the host will run for a guest, and the classes a",
             f"// guest may name. {denied} metal-cpp entries are left off (host files, processes, Mach ports...).",
             "// objargs: per argument, the class or protocol an object argument must be (\"*\" any object, empty",
             "// for a non-object argument, NSArray<P> an array whose every element is a P), from metal-cpp's",
             "// parameter types. A method with an index, offset or range argument nothing checks is left off",
             f"// ({len(set(unchecked))} of them: poc/mtlcpp/gen/out/unchecked.txt).",
             "static const struct { const char* owner; const char* selector; unsigned char is_class; const char* objargs; } kAllow[] = {"]
    lines += [f'    {{"{o}", "{sel}", {c}, "{a}"}},' for o, sel, c, a in sorted(rows)]
    lines += ["};", "", "static const char* const kAllowClasses[] = {"]
    lines += [f'    "{c}",' for c in lookup]
    lines += ["};", "",
              "// Block parameters the host may take from a guest (selector, argument index): kinds of the",
              "// block's own parameters (@ object, Q integer word), from metal-cpp's declarations, never",
              "// from the guest. once: Metal calls the block a single time.",
              "static const struct { const char* selector; unsigned arg; const char* kinds; unsigned char once; } kBlocks[] = {"]
    lines += [f'    {{"{sel}", {a}, "{k}", {o}}},' for (sel, a), (k, o) in sorted(host_blocks.items())]
    lines += ["};", "",
              "// Arguments where the method writes back a single object (NSError**, reflection): the only",
              "// pointer-to-object parameters the host lets a guest name as an out-parameter, or pass NULL to.",
              "static const struct { const char* selector; unsigned arg; } kOutParams[] = {"]
    lines += [f'    {{"{sel}", {i}}},' for sel, i in out_params(entries) if (sel in {s_ for _, s_, _, _ in rows})]
    lines += ["};", "",
              "// Fixed-size descriptor arrays: an index at or past the size is refused (gen.py DESCRIPTOR_ARRAYS).",
              "static const struct { const char* cls; unsigned size; } kDescriptorArrays[] = {"]
    lines += [f'    {{"{c}", {n}}},' for c, n in sorted(DESCRIPTOR_ARRAYS.items())]
    lines += ["};", "",
              "// Exported constants a guest may ask for by name (metal-cpp's object constants).",
              "static const char* const kConstants[] = {"]
    lines += [f'    "{c}",' for c, info in sorted(consts.items()) if info["object"] and not info["weak"]]
    lines += ["};", ""]
    open(host, "w").write("\n".join(lines))
    open(os.path.join(OUT, "unchecked.txt"), "w").write(
        "# Generated by gen.py. Methods left off the host allowlist because an index, offset or range argument\n"
        "# (in parentheses) has no host check and no reviewed exemption (gen.py unchecked_slot_args).\n"
        + "".join(f"{u}\n" for u in sorted(set(unchecked))))
    print(f"host allowlist: {len(rows)} entries, {len(lookup)} classes, {denied} denied ({len(set(unchecked))} unchecked slots)")


def write_report(entries, structs, conflicts, unresolved):
    t = collections.Counter(e["transport"] for e in entries)
    sels = {e["selector"] for e in entries}
    shapes = collections.Counter((e["ret"], tuple(e["args"])) for e in entries)
    odd = collections.Counter(k for e in entries for k in [e["ret"]] + e["args"]
                              if k.startswith("!") or k.startswith("^?"))
    r = ["# metal-cpp signature coverage", "",
         f"Generated by `gen.py` from metal-cpp `{json.load(open(os.path.join(OUT, 'signatures.json')))['metal_cpp']}`.", "",
         f"- Call sites with a resolved selector: {len(calls) - unresolved} ({unresolved} unresolved)",
         f"- Distinct (selector, signature) entries: {len(entries)}; distinct selectors: {len(sels)}",
         f"- Distinct signature shapes: {len(shapes)}",
         f"- Structs passed by value: {len(structs)} ({', '.join(f'{n} {s['size']}B' for n, s in sorted(structs.items()))})",
         f"- Selectors whose signature differs by receiver class: {len(conflicts)} (the table is keyed by class and selector)", "",
         "| Transport | Entries |", "|---|---|"]
    for k in ("async", "pipelined", "sync", "special", "unsupported"):
        r.append(f"| {k} | {t.get(k, 0)} |")
    if odd:
        r += ["", "Types the generator could not classify:", ""] + [f"- `{k}` x{n}" for k, n in odd.most_common()]
    if conflicts:
        r += ["", "Selectors with class-dependent signatures:", ""] + [f"- `{s}`: {v}" for s, v in sorted(conflicts.items())]
    r += ["", "Special entries by reason:", ""]
    reasons = collections.Counter()
    for e in entries:
        if e["transport"] != "special":
            continue
        ks = [e["ret"]] + e["args"]
        if e["selector"] in SPECIAL_SELECTORS:
            reasons["memory or lifetime (hand-written)"] += 1
        elif "?" in e["args"]:
            reasons["block argument"] += 1
        elif any(k in ("^v",) for k in ks):
            reasons["raw pointer"] += 1
        elif "[]" in ks:
            reasons["C array"] += 1
        else:
            reasons["other: " + ",".join(sorted({k for k in ks if not re.match(r"^[vBcCsSiIqQfd@:*]$|^\{", k)}))] += 1
    r += [f"- {k}: {n}" for k, n in reasons.most_common()]
    open(os.path.join(OUT, "coverage.md"), "w").write("\n".join(r) + "\n")
    print("\n".join(r[:16]))


if __name__ == "__main__":
    main()
