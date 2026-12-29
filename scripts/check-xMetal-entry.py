#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Check the public iOS Metal protocol ABI and xMetal object files. Never open a phone."""
import argparse
import ctypes as C
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
HERE = ROOT / "drivers/xMetal"
BASE = ("Device", "Buffer", "Texture", "CommandQueue", "CommandBuffer", "BlitCommandEncoder")
EXTRA = ("Library", "Function", "ComputePipelineState", "ComputeCommandEncoder")
RENDER = ("RenderPipelineState", "RenderCommandEncoder")
RELATED = ("MTLRenderCommandEncoder", "MTLRenderPipelineState", "MTLDrawable", "MTLFence",
           "MTLEvent", "MTLSharedEvent", "MTLSamplerState", "MTLDepthStencilState",
           "MTL4CommandQueue", "MTL4CommandBuffer", "MTL4RenderCommandEncoder",
           "MTL4ComputeCommandEncoder")
TARGET = "arm64e-apple-ios27.0"


def run(*args):
    return subprocess.check_output(args, text=True, timeout=120).strip()


def require(value, message):
    if not value:
        raise RuntimeError(message)


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


# Public libclang C indexing API, supplied by the same Xcode as the target SDK.
P, U, I, S = C.c_void_p, C.c_uint, C.c_int, C.c_char_p


class Cursor(C.Structure):
    _fields_ = [("kind", U), ("xdata", I), ("data", P * 3)]


class String(C.Structure):
    _fields_ = [("data", P), ("flags", U)]


class Type(C.Structure):
    _fields_ = [("kind", U), ("data", P * 2)]


class Index:
    def __init__(self):
        clang = Path(run("xcrun", "--find", "clang"))
        self.lib = C.CDLL(str(clang.parents[1] / "lib/libclang.dylib"))
        self.callback = C.CFUNCTYPE(U, Cursor, Cursor, P)
        for name, result, *args in [
            ("getCString", S, String), ("disposeString", None, String),
            ("getCursorSpelling", String, Cursor), ("getCursorUSR", String, Cursor),
            ("getCursorKindSpelling", String, U), ("getDeclObjCTypeEncoding", String, Cursor),
            ("Cursor_isObjCOptional", U, Cursor), ("getCursorAvailability", I, Cursor),
            ("getCursorResultType", Type, Cursor), ("getCursorType", Type, Cursor),
            ("getTypeSpelling", String, Type), ("Cursor_getNumArguments", I, Cursor),
            ("Cursor_getArgument", Cursor, Cursor, U),
            ("visitChildren", U, Cursor, self.callback, P), ("createIndex", P, I, I),
            ("parseTranslationUnit", P, P, S, C.POINTER(S), I, P, U, U),
            ("getNumDiagnostics", U, P), ("getTranslationUnitCursor", Cursor, P),
            ("disposeTranslationUnit", None, P), ("disposeIndex", None, P)
        ]:
            fn = getattr(self.lib, "clang_" + name)
            fn.restype, fn.argtypes = result, args
            setattr(self, name, fn)

    def text(self, obj):
        try:
            return (self.getCString(obj) or b"").decode("utf-8")
        finally:
            self.disposeString(obj)

    def signature(self, method):
        types = [self.getCursorResultType(method)]
        n = self.Cursor_getNumArguments(method)
        require(n >= 0, "could not inspect ObjC method arguments")
        for i in range(n):
            types.append(self.getCursorType(self.Cursor_getArgument(method, i)))
        result = [self.text(self.getTypeSpelling(t)) for t in types]
        encoding = self.text(self.getDeclObjCTypeEncoding(method))
        require(encoding and all(result), "incomplete ObjC type information")
        return dict(encoding=encoding, types=result,
                    optional=bool(self.Cursor_isObjCOptional(method)),
                    deprecated=self.getCursorAvailability(method) == 1)

    def inspect(self, path, args):
        # Visit declarations only from public Metal and xMetal headers. Include
        # compiler-generated property accessors and protocol inheritance.
        methods, bases, globals_, errors = {}, {}, set(), []
        index = self.createIndex(0, 1)
        tu = None

        @self.callback
        def visit(c, parent, _):
            try:
                if c.kind == 8:  # CXCursor_FunctionDecl
                    name = self.text(self.getCursorSpelling(c))
                    if name.startswith("MTL") and self.getCursorAvailability(c) < 2:
                        globals_.add(name)
                elif c.kind in (11, 12, 13):  # Interface, category, protocol
                    ident = self.text(self.getCursorUSR(c))
                    if re.fullmatch(r"c:objc\((?:cs|cy)\)xMetal\w+(?:@\w+)?", ident) or \
                       ident.startswith("c:objc(pl)MTL"):
                        return 2
                elif c.kind in (16, 41):  # Instance method or inherited protocol
                    if self.getCursorAvailability(c) >= 2:
                        return 1
                    ident = self.text(self.getCursorUSR(parent))
                    owner = ident.partition(")")[2].split("@")[0]
                    name = self.text(self.getCursorSpelling(c))
                    if not owner.startswith(("MTL", "xMetal")):
                        return 1
                    if c.kind == 41:
                        if name.startswith("MTL"):
                            bases.setdefault(owner, set()).add(name)
                    else:
                        d = methods.setdefault(owner, {})
                        sig = self.signature(c)
                        require(name not in d or d[name] == sig, f"ambiguous {owner}.{name}")
                        d[name] = sig
                return 1
            except Exception as exc:
                errors.append(exc)
                return 0

        try:
            argv = (S * len(args))(*(str(x).encode() for x in args))
            tu = self.parseTranslationUnit(index, str(path).encode(), argv, len(args), None, 0, 64)
            require(tu and self.getNumDiagnostics(tu) == 0, "libclang diagnostics in public input")
            stopped = self.visitChildren(self.getTranslationUnitCursor(tu), visit, None)
            if errors:
                raise errors[0]
            require(not stopped, "public API traversal stopped")
        finally:
            if tu:
                self.disposeTranslationUnit(tu)
            self.disposeIndex(index)
        require({"MTLCreateSystemDefaultDevice", "MTLCopyAllDevices"} <= globals_, "missing public factories")
        require("MTLResource" in bases.get("MTLBuffer", ()), "resource inheritance was not visited")
        require("setLabel:" in methods["xMetalBuffer"], "implicit property setter was not visited")
        require("registryID" in methods["MTLDevice"] and "isLowPower" not in methods["MTLDevice"],
                "wrong target availability")
        require(methods["MTLDevice"]["convertSparsePixelRegions:toTileRegions:withTileSize:alignmentMode:numRegions:"]["optional"],
                "optional requirements misclassified")
        return methods, bases, sorted(globals_)


def inherited(protocol, methods, bases, stack=()):
    require(protocol not in stack, "protocol inheritance cycle")
    result = {}
    for base in sorted(bases.get(protocol, ())):
        result.update(inherited(base, methods, bases, stack + (protocol,)))
    for selector, method in methods.get(protocol, {}).items():
        if selector in result:
            require(result[selector]["encoding"] == method["encoding"], "inconsistent inherited ABI")
        result[selector] = dict(method, definedBy=protocol)
    return result


def audit_class(name, methods, bases, emitted):
    cls, proto = "xMetal" + name, "MTL" + name
    required, optional = {}, {}
    public = methods[cls]
    missing_code = sorted(set(public) - emitted.get(cls, set()))
    shared, differing = {}, {}
    for selector, api in sorted(inherited(proto, methods, bases).items()):
        (optional if api["optional"] else required)[selector] = api
        if selector not in public or selector in missing_code:
            continue
        local = public[selector]
        if local["encoding"] != api["encoding"]:
            differing[selector] = dict(expected=api["encoding"], observed=local["encoding"])
        else:
            shared[selector] = dict(encoding=api["encoding"], sameSpelling=local["types"] == api["types"],
                                    public=api["types"], local=local["types"])
    missing = sorted(set(required) - set(shared))
    require(required, f"empty {proto} method set")
    return dict(protocol=proto, directPublicConformance=proto in bases.get(cls, set()),
                required=len(required), deprecatedRequired=sum(m["deprecated"] for m in required.values()),
                optional=sorted(optional), emittedWithMatchingRequiredEncoding=len(required) - len(missing),
                missingRequired=missing, missingClientImplementation=missing_code, mismatchedEncoding=differing,
                differentDeclaredTypes=sorted(k for k, v in shared.items() if not v["sameSpelling"]),
                sameEncoding=shared, requiredMethods=required)


def graph_check(sdk, out, methods, functions, names):
    # Independent public declaration pass. ExtractAPI represents a property
    # once, whereas libclang emits its getter and (if mutable) setter.
    headers = Path(sdk)/"System/Library/Frameworks/Metal.framework/Headers"
    with tempfile.TemporaryDirectory(dir=out) as work:
        path = Path(work)/"symbols.json"
        run("xcrun", "--sdk", "iphoneos", "clang", "-extract-api", "-x", "objective-c-header",
            "-target", TARGET, "-fobjc-arc", "-fblocks", headers/"Metal.h", *sorted(headers.glob("*.h")),
            "-o", path)
        graph = json.loads(path.read_text())
    def allowed(symbol):
        for item in symbol.get("availability", []):
            if item.get("domain") not in ("ios", "*"):
                continue
            if item.get("isUnconditionallyUnavailable"):
                return False
            def version(field):
                return tuple(item[field].get(key, 0) for key in ("major", "minor", "patch"))
            if item.get("introduced") and version("introduced") > (27, 0, 0):
                return False
            if item.get("obsoleted") and version("obsoleted") <= (27, 0, 0):
                return False
        return True
    top = set()
    direct = {}
    for symbol in graph["symbols"]:
        if not allowed(symbol):
            continue
        key = symbol["identifier"]["precise"]
        if key.startswith("c:@F@MTL"):
            top.add(symbol["names"]["title"])
        match = re.fullmatch(r"c:objc\(pl\)(MTL\w+)\((im|py)\)(.+)", key)
        if not match:
            continue
        owner, kind, selector = match.groups()
        bucket = direct.setdefault(owner, set())
        if kind == "im":
            bucket.add(selector)
        else:
            decl = "".join(f["spelling"] for f in symbol["declarationFragments"])
            getter = re.search(r"\bgetter\s*=\s*(\w+)", decl)
            setter = re.search(r"\bsetter\s*=\s*(\w+:)", decl)
            bucket.add(getter[1] if getter else selector)
            if "readonly" not in decl:
                bucket.add(setter[1] if setter else "set" + selector[0].upper() + selector[1:] + ":")
    require(top == set(functions), f"public function inventory differs: {top ^ set(functions)}")
    result = {}
    protocols = ["MTL" + name for name in names] + ["MTLCommandEncoder", "MTLResource", "MTLAllocation"]
    for owner in dict.fromkeys(protocols + list(RELATED)):
        observed = set(methods.get(owner, {}))
        expected = direct.get(owner, set())
        require(observed == expected, f"availability or selector mismatch in {owner}: {observed ^ expected}")
        result[owner] = len(observed)
    return result


def phone_audit(binary):
    platform = run("xcrun", "vtool", "-show-build", binary)
    require(re.search(r"platform\s+IOS\s+minos\s+27\.0\b", platform), "incorrect iOS deployment target")
    require(run("xcrun", "lipo", "-archs", binary) == "arm64e", "incorrect architecture")


def exported_mtl_classes(sdk):
    tbd = Path(sdk) / "System/Library/Frameworks/Metal.framework/Metal.tbd"
    text = tbd.read_text()
    m = re.search(r"objc-classes:\s*\[(.*?)\]", text, re.S)
    require(m, "could not parse objc-classes from Metal.tbd")
    return {c.strip() for c in m.group(1).split(",") if c.strip().startswith("_MTL")}


def macos_class_method_encodings(class_names):
    """Query macOS Metal.framework runtime for inherited _MTL* instance methods and type encodings."""
    objc = C.CDLL("/usr/lib/libobjc.A.dylib")
    C.CDLL("/System/Library/Frameworks/Metal.framework/Metal")
    objc.objc_lookUpClass.restype = P
    objc.objc_lookUpClass.argtypes = [S]
    objc.class_getSuperclass.restype = P
    objc.class_getSuperclass.argtypes = [P]
    objc.class_getName.restype = S
    objc.class_getName.argtypes = [P]
    objc.class_copyMethodList.restype = C.POINTER(P)
    objc.class_copyMethodList.argtypes = [P, C.POINTER(U)]
    objc.method_getName.restype = P
    objc.method_getName.argtypes = [P]
    objc.method_getTypeEncoding.restype = S
    objc.method_getTypeEncoding.argtypes = [P]
    objc.sel_getName.restype = S
    objc.sel_getName.argtypes = [P]
    libc = C.CDLL("/usr/lib/libSystem.B.dylib")
    libc.free.argtypes = [P]
    result = {}
    for name in sorted(class_names):
        cls = objc.objc_lookUpClass(name.encode())
        if not cls:
            continue
        methods = {}
        cur = cls
        while cur:
            cname = objc.class_getName(cur).decode()
            if cname == "NSObject":
                break
            cnt = U(0)
            arr = objc.class_copyMethodList(cur, C.byref(cnt))
            if arr:
                for i in range(cnt.value):
                    sel = objc.sel_getName(objc.method_getName(arr[i])).decode()
                    enc = objc.method_getTypeEncoding(arr[i])
                    if sel not in methods and enc:
                        methods[sel] = enc.decode()
                libc.free(arr)
            cur = objc.class_getSuperclass(cur)
        result[name] = methods
    return result


def macos_class_methods(class_names):
    """Query macOS Metal.framework runtime for inherited _MTL* instance methods."""
    return {k: set(v) for k, v in macos_class_method_encodings(class_names).items()}


SPI_REQUIREMENTS = {
    "xMetalBlitCommandEncoder": ("globalTraceObjectID", "getType", "getDriverUniqueID", "commandBuffer"),
    "xMetalComputeCommandEncoder": ("globalTraceObjectID", "getType", "getDriverUniqueID", "commandBuffer"),
    "xMetalRenderCommandEncoder": ("globalTraceObjectID", "getType", "getDriverUniqueID", "commandBuffer"),
    "xMetalParallelRenderCommandEncoder": ("globalTraceObjectID", "getType", "getDriverUniqueID", "commandBuffer"),
    "xMetalAccelerationStructureCommandEncoder": ("globalTraceObjectID", "getType", "getDriverUniqueID", "commandBuffer"),
    "xMetalResourceStateCommandEncoder": ("globalTraceObjectID", "getType", "getDriverUniqueID", "commandBuffer"),
    "xMetalTileCommandEncoder": ("globalTraceObjectID", "getType", "getDriverUniqueID", "commandBuffer"),
    "xMetal4ComputeCommandEncoder": ("globalTraceObjectID", "getType", "commandBuffer"),
    "xMetal4RenderCommandEncoder": ("globalTraceObjectID", "getType", "commandBuffer"),
    "xMetal4MachineLearningCommandEncoder": ("globalTraceObjectID", "getType", "commandBuffer"),
    "xMetalCommandBuffer": ("globalTraceObjectID", "isProfilingEnabled"),
    "xMetalCommandQueue": (
        "globalTraceObjectID", "isProfilingEnabled", "finish",
        "availableCounters", "requestCounters:",
    ),
    "xMetal4CommandBuffer": ("globalTraceObjectID",),
    "xMetal4CommandQueue": ("globalTraceObjectID",),
    "xMetalIOCommandQueue": ("globalTraceObjectID",),
    "xMetalIOCommandBuffer": ("globalTraceObjectID",),
    "xMetalSharedEvent": ("IOSurfaceSharedEvent", "supportsRollback"),
    "xMetalBuffer": (
        "resourceIndex", "uniqueIdentifier", "gpuHandle", "allocationID",
        "unfilteredResourceOptions", "isComplete", "isWriteComplete", "isPurgeable",
        "waitUntilComplete", "doesAliasResource:", "doesAliasAllResources:count:",
        "doesAliasAnyResources:count:", "protectionOptions", "resourceSize",
    ),
    "xMetalTexture": (
        "resourceIndex", "uniqueIdentifier", "gpuHandle", "allocationID",
        "unfilteredResourceOptions", "isComplete", "isWriteComplete", "isPurgeable",
        "waitUntilComplete", "doesAliasResource:", "doesAliasAllResources:count:",
        "doesAliasAnyResources:count:", "protectionOptions", "gpuAddress",
    ),
    "xMetalIndirectCommandBuffer": (
        "resourceIndex", "uniqueIdentifier", "gpuHandle", "allocationID",
        "unfilteredResourceOptions", "isComplete", "isWriteComplete", "isPurgeable",
        "waitUntilComplete", "doesAliasResource:", "doesAliasAllResources:count:",
        "doesAliasAnyResources:count:", "protectionOptions", "gpuAddress",
    ),
    "xMetalComputePipelineState": ("resourceIndex", "uniqueIdentifier", "gpuHandle"),
    "xMetalRenderPipelineState": ("resourceIndex", "uniqueIdentifier", "gpuHandle"),
    "xMetalSamplerState": ("resourceIndex", "uniqueIdentifier", "gpuHandle"),
    "xMetalDepthStencilState": ("resourceIndex", "uniqueIdentifier"),
    "xMetalHeap": ("unfilteredResourceOptions", "protectionOptions", "gpuAddress", "detachBacking"),
}


def parse_objc_metadata(metadata):
    """Parse __DATA_CONST,__objc_classlist and __objc_catlist from otool -ov."""
    classes = {}
    actual_inst = {}
    actual_cls = {}
    sec_re = re.compile(r"^Contents of \(([^,]+),([^)]+)\) section$", re.M)
    sections = [(m.group(1), m.group(2), m.start(), m.end()) for m in sec_re.finditer(metadata)]

    def section_text(target_seg, target_sec):
        for i, (seg, sec, _, end) in enumerate(sections):
            if seg == target_seg and sec == target_sec:
                limit = sections[i + 1][2] if i + 1 < len(sections) else len(metadata)
                return metadata[end:limit]
        return ""

    def parse_method_block(lines, start_idx, indent, out_map, out_enc, cls_name, sign):
        i = start_idx
        while i < len(lines):
            line = lines[i]
            if not line.strip():
                i += 1
                continue
            cur_indent = len(line) - len(line.lstrip())
            if cur_indent <= indent:
                break
            m_t = re.match(r"^\s*types\s+\S+(?:\s+\(\S+\))?\s+(.+?)\s*$", line)
            if m_t and i + 1 < len(lines):
                m_i = re.match(r"^\s*imp\s+[^\n]*?\s+([+-])\[(\S+?)(?:\(\S+\))? (\S+)\]\s*$", lines[i + 1])
                if m_i:
                    abi = m_t.group(1)
                    msign, mcls, sel = m_i.groups()
                    owner = cls_name or mcls
                    out_map[sel] = abi
                    if msign == sign:
                        key = (owner, sel)
                        require(key not in out_enc or out_enc[key] == abi, f"ambiguous method {key}")
                        out_enc[key] = abi
                    i += 2
                    continue
            i += 1
        return i

    def parse_protocol_block(lines, start_idx, indent):
        protos = []
        i = start_idx
        while i < len(lines):
            line = lines[i]
            if not line.strip():
                i += 1
                continue
            cur_indent = len(line) - len(line.lstrip())
            if cur_indent <= indent:
                break
            if cur_indent == indent + 4:
                m_p = re.match(r"^\s*name\s+\S+\s+(\S+)\s*$", line)
                if m_p:
                    protos.append(m_p.group(1))
            i += 1
        return protos, i

    # 1. Classlist
    cls_text = section_text("__DATA_CONST", "__objc_classlist")
    lines = cls_text.splitlines()
    cur_cls = None
    in_meta = False
    i = 0
    while i < len(lines):
        line = lines[i]
        m_hdr = re.match(r"^(?:0x)?[0-9a-f]+\s+(?:0x)?[0-9a-f]+\s+_OBJC_CLASS_\$_(\S+)\s*$", line)
        if m_hdr:
            cur_cls = m_hdr.group(1)
            in_meta = False
            classes[cur_cls] = {
                "superclass": None,
                "baseProtocols": [],
                "instanceMethods": {},
                "classMethods": {},
            }
            i += 1
            continue
        if cur_cls is None:
            i += 1
            continue
        if line.startswith("Meta Class"):
            in_meta = True
            i += 1
            continue
        if not in_meta:
            m_sup = re.match(r"^    superclass\s+\S+\s+(?:_OBJC_CLASS_\$_)?(\S+)", line)
            if m_sup:
                sup = m_sup.group(1)
                classes[cur_cls]["superclass"] = None if sup.startswith("0x") else sup
                i += 1
                continue
        indent = len(line) - len(line.lstrip())
        stripped = line.strip()
        if stripped.startswith("baseMethods ") and indent == 8:
            target = classes[cur_cls]["classMethods"] if in_meta else classes[cur_cls]["instanceMethods"]
            enc_target = actual_cls if in_meta else actual_inst
            i = parse_method_block(lines, i + 1, indent, target, enc_target, cur_cls, "+" if in_meta else "-")
            continue
        if not in_meta and stripped.startswith("baseProtocols ") and indent == 8:
            protos, i = parse_protocol_block(lines, i + 1, indent)
            for p in protos:
                if p not in classes[cur_cls]["baseProtocols"]:
                    classes[cur_cls]["baseProtocols"].append(p)
            continue
        i += 1

    # 2. Catlist (categories attached to xMetal* classes)
    cat_text = section_text("__DATA_CONST", "__objc_catlist")
    clines = cat_text.splitlines()
    cur_cat_cls = None
    i = 0
    while i < len(clines):
        line = clines[i]
        m_cls = re.match(r"^    cls\s+\S+\s+_OBJC_CLASS_\$_(\S+)\s*$", line)
        if m_cls:
            cur_cat_cls = m_cls.group(1)
            classes.setdefault(cur_cat_cls, {
                "superclass": None,
                "baseProtocols": [],
                "instanceMethods": {},
                "classMethods": {},
            })
            i += 1
            continue
        if line.startswith("0") and "_OBJC_$_CATEGORY_" in line:
            cur_cat_cls = None
            i += 1
            continue
        if cur_cat_cls is None:
            i += 1
            continue
        indent = len(line) - len(line.lstrip())
        stripped = line.strip()
        if stripped.startswith("instanceMethods ") and indent == 4:
            i = parse_method_block(
                clines, i + 1, indent,
                classes[cur_cat_cls]["instanceMethods"], actual_inst, cur_cat_cls, "-"
            )
            continue
        if stripped.startswith("classMethods ") and indent == 4:
            i = parse_method_block(
                clines, i + 1, indent,
                classes[cur_cat_cls]["classMethods"], actual_cls, cur_cat_cls, "+"
            )
            continue
        if stripped.startswith("protocols ") and indent == 4:
            protos, i = parse_protocol_block(clines, i + 1, indent)
            for p in protos:
                if p not in classes[cur_cat_cls]["baseProtocols"]:
                    classes[cur_cat_cls]["baseProtocols"].append(p)
            continue
        i += 1

    return classes, actual_inst, actual_cls


def bundle_abi(binary, methods, bases, out, strict, sdk, require_spi):
    phone_audit(binary)
    nm_lines = run("xcrun", "nm", "-j", binary)
    inst_syms = set(re.findall(r"(?m)^-\[(xMetal\w+)(?:\(\w+\))? (\S+)\]$", nm_lines))
    cls_syms = set(re.findall(r"(?m)^\+\[(xMetal\w+)(?:\(\w+\))? (\S+)\]$", nm_lines))
    metadata = run("xcrun", "otool", "-ov", binary)
    objc_classes, actual, actual_cls = parse_objc_metadata(metadata)
    require(inst_syms and inst_syms == set(actual),
            f"incomplete ObjC instance method metadata (nm-otool={len(inst_syms - set(actual))}, otool-nm={len(set(actual) - inst_syms)})")
    require(cls_syms == set(actual_cls),
            f"incomplete ObjC class method metadata (nm-otool={len(cls_syms - set(actual_cls))}, otool-nm={len(set(actual_cls) - cls_syms)})")
    tbd_classes = exported_mtl_classes(sdk)
    used_mtl = {info["superclass"] for info in objc_classes.values()
                if info["superclass"] and info["superclass"] in tbd_classes}
    mac_encodings = macos_class_method_encodings(used_mtl)

    def effective_encodings(cls_name, seen=()):
        if not cls_name or cls_name in seen:
            return {}
        info = objc_classes.get(cls_name)
        if not info:
            return {}
        merged = {}
        sup = info["superclass"]
        if sup in objc_classes:
            merged.update(effective_encodings(sup, seen + (cls_name,)))
        elif sup in tbd_classes:
            merged.update(mac_encodings.get(sup, {}))
        for sel, enc in info["instanceMethods"].items():
            merged[sel] = enc
        return merged

    classes = {cls for cls, _ in actual}
    coverage, unmapped = {}, {}
    for proto in sorted(k for k in methods if k.startswith("MTL")):
        cls = "xMetalQueueEvent" if proto == "MTLEvent" else "xMetal" + proto[3:]
        api = inherited(proto, methods, bases)
        required = {k for k, v in api.items() if not v["optional"]}
        if cls not in classes:
            unmapped[proto] = sorted(required)
            continue
        eff = effective_encodings(cls)
        missing = sorted(k for k in required if k not in eff)
        incompatible = {k: [v["encoding"], eff[k]] for k, v in api.items()
                        if k in eff and eff[k] != v["encoding"]}
        n = len(required) - len(missing) - len(required & incompatible.keys())
        coverage[proto] = dict(provider=cls, required=len(required), matched=n,
                               missing=missing, incompatible=incompatible)
        print(f"{proto:<34} {n:3}/{len(required):3} required, {len(incompatible)} incompatible")
    report = dict(target=TARGET, binary=str(binary), interfaces=coverage, unmapped=unmapped,
                  limitation="Direct implementations, categories, and macOS-verified inherited _MTL* encodings. No runtime behavior tested.")
    (out/"bundle-abi.json").write_text(json.dumps(report, indent=2)+"\n")
    print(f"{len(coverage)} direct providers, {len(unmapped)} protocols without a mapped class")

    spi_missing_any = False
    check_spi = require_spi or strict
    if check_spi:
        mac_methods = {k: set(v) for k, v in mac_encodings.items()}

        def effective_methods(cls_name, seen=()):
            if not cls_name or cls_name in seen:
                return set(), set()
            info = objc_classes.get(cls_name)
            if not info:
                return set(), set()
            direct = set(info["instanceMethods"])
            inherited_sels = set()
            sup = info["superclass"]
            if sup in objc_classes:
                sd, si = effective_methods(sup, seen + (cls_name,))
                inherited_sels |= sd | si
            elif sup in tbd_classes:
                inherited_sels |= mac_methods.get(sup, set())
            return direct, inherited_sels

        spi_report = {}
        print("\nSPI audit (--require-spi/--require-coverage):")
        for cls_name, req_sels in sorted(SPI_REQUIREMENTS.items()):
            info = objc_classes.get(cls_name)
            if not info:
                spi_report[cls_name] = dict(present=False, superclass=None, protocols=[],
                                            direct=[], inherited=[], missing=list(req_sels))
                spi_missing_any = True
                print(f"  {cls_name:<42} MISSING CLASS")
                continue
            direct, inh = effective_methods(cls_name)
            avail = direct | inh
            miss = sorted(s for s in req_sels if s not in avail)
            if miss:
                spi_missing_any = True
            spi_report[cls_name] = dict(
                present=True,
                superclass=info["superclass"],
                superclassExportedInTBD=info["superclass"] in tbd_classes,
                protocols=info["baseProtocols"],
                direct=sorted(s for s in req_sels if s in direct),
                inherited=sorted(s for s in req_sels if s not in direct and s in inh),
                missing=miss,
            )
            sup_label = info["superclass"] or "None"
            print(f"  {cls_name:<42} : {sup_label:<28} {len(req_sels)-len(miss):2}/{len(req_sels):2} SPI"
                  + (f"  MISSING={miss}" if miss else ""))
        (out/"spi-audit.json").write_text(json.dumps({
            "target": TARGET,
            "binary": str(binary),
            "classes": spi_report,
        }, indent=2) + "\n")
    if any(row["incompatible"] for row in coverage.values()):
        return 1
    if check_spi and spi_missing_any:
        return 3
    return 2 if strict and (any(unmapped.values()) or any(row["missing"] for row in coverage.values())) else 0


def link_probe(out, host):
    source = HERE / "tests/MetalEntry.mm"
    flags = ["-std=c++17", "-fobjc-arc", "-fblocks", "-Wall", "-Wextra", "-Werror",
             "-O2", "-fstack-protector-strong", source]
    libs = [x for f in ["Foundation", "CoreFoundation", "Metal", "IOKit"] for x in ["-framework", f]]
    probe = out / "xMetal-entry-ios"
    run("xcrun", "--sdk", "iphoneos", "clang++", *flags, "-target", TARGET, *libs, "-o", probe)
    phone_audit(probe)
    undefined = set(run("xcrun", "nm", "-uj", probe).splitlines())
    require({"_MTLCreateSystemDefaultDevice", "_MTLCopyAllDevices", "_IORegistryEntryIDMatching",
             "_IORegistryEntryGetParentEntry", "_IORegistryEntryGetRegistryEntryID", "_IOObjectConformsTo",
             "_IOServiceMatching", "_object_getClass", "_class_getImageName", "_class_getSuperclass",
             "_class_conformsToProtocol", "_IORegistryEntryGetChildIterator", "_IOIteratorNext",
             "_IOIteratorIsValid", "_IOObjectIsEqualTo"} <= undefined, "probe calls missing")
    require(not any(x.startswith(("_IOServiceOpen", "_IOConnect", "_dlopen", "_dlsym", "_objc_load"))
                    for x in undefined), "unexpected driver open or loader")
    # Never link a local xMetal client into the factory observer.
    symbols = run("xcrun", "nm", "-j", probe)
    require(not re.search(r"OBJC_(?:META)?CLASS_\$_xMetal|[-+]\[xMetal|\d+xmetal\d+driver", symbols),
            "xMetal implementation in the independent observer")
    deps = run("xcrun", "otool", "-L", probe)
    require(not any("xmetal" in line.lower() for line in deps.splitlines()[1:]),
            "xMetal dependency in the independent observer")
    require(not any(word in deps.lower() for word in
                    ["privateframeworks", "vulkan", "turnip", "adrenometal", "metal2vulkan"]),
            "unexpected probe dependency")
    result = dict(iosSHA256=digest(probe), sourceSHA256=digest(source), deviceExecuted=False)
    if host:
        mac = out / "xMetal-entry-host"
        run("xcrun", "--sdk", "macosx", "clang++", *flags, "-mmacosx-version-min=13.0",
            *libs, "-o", mac)
        p = subprocess.run([mac], text=True, stdout=subprocess.PIPE, timeout=30)
        require(p.returncode in range(2, 13), "host probe cannot identify the iOS system factory")
        observation = json.loads(p.stdout)
        require(observation["status"] == p.returncode and
                observation["factoryIdentityObserved"] is False, "inconsistent discovery result")
        require(observation["scope"] == "default-device-only" and
                observation["channelIDSource"] == "first-matching-service" and
                all(observation[k] is False for k in ("channelOpened", "binaryVerified",
                                                      "rendererSelectionVerified", "workVerified",
                                                      "presentationVerified")),
                "entry observation cannot prove submission or presentation")
        require(int(observation["providerMatches"]) ==
                int(observation["directProvider"]) + int(observation["viaAccelerator"]),
                "ambiguous provider route")
        result["macOS"] = observation
    return result


def main():
    a = argparse.ArgumentParser(description=__doc__)
    a.add_argument("--framework", type=Path, default=ROOT.parent/"UniXNU")
    a.add_argument("--soc", type=Path, default=ROOT.parent/"UniXNU-sm8850-common")
    a.add_argument("--driver", type=Path, default=HERE)
    a.add_argument("--system-bundle", type=Path, help="inspect the final iOS xMetal Mach-O against SDK protocols")
    a.add_argument("--compiler", type=Path, help="optional A840 compiler output with ios/include")
    a.add_argument("--render", action="store_true", help="also include native render classes and categories")
    a.add_argument("--out", type=Path, required=True)
    a.add_argument("--probe-host", action="store_true", help="also observe the Mac's public Metal selection")
    a.add_argument("--require-coverage", action="store_true",
                   help="reject missing required methods, unresolved source types or missing conformance")
    a.add_argument("--require-spi", action="store_true",
                   help="also audit __objc_classlist inheritance and required MTL*SPI selectors")
    options = a.parse_args()
    if options.render and not options.compiler:
        a.error("--render requires --compiler")
    out = options.out.resolve()
    out.mkdir(parents=True, exist_ok=True)
    os.environ.update(TMPDIR=str(out), CLANG_MODULE_CACHE_PATH=str(out/"clang-cache"))
    src = options.driver.resolve()
    sdk = run("xcrun", "--sdk", "iphoneos", "--show-sdk-path")
    resource = run("xcrun", "--sdk", "iphoneos", "clang", "-print-resource-dir")
    includes = [src,options.framework.resolve()/"drivers/Adreno740",options.soc.resolve()/"gpu"]
    names = BASE
    modules = ["xMetal"]
    if options.compiler:
        includes.append(options.compiler.resolve()/"ios/include")
        names += EXTRA
        modules += ["xMetalLibrary", "xMetalIOSurface"]
    if options.render:
        names += RENDER
        modules += ["xMetalRender"]
    flags = ["-target", TARGET, "-fobjc-arc", "-fblocks", "-fno-modules",
             "-isysroot", sdk, "-resource-dir", resource, *[v for d in includes for v in ["-I", d]]]
    if options.compiler:
        flags.append("-DXMETAL_FDL=1")
    source = out / "entry-public.m"
    source.write_text("#import <Metal/Metal.h>\n" + "".join(f'#import "{m}.h"\n' for m in modules))
    methods, bases, functions = Index().inspect(source, ["-x", "objective-c", *flags])
    if options.system_bundle:
        return bundle_abi(options.system_bundle.resolve(), methods, bases, out, options.require_coverage, sdk, options.require_spi)
    direct = graph_check(sdk, out, methods, functions, names)
    related = {p: sorted(k for k, v in inherited(p, methods, bases).items() if not v["optional"])
               for p in RELATED}
    emitted = {}
    channel = src/"IOKitChannel.cpp"
    channel_source = re.sub(r"\s+", "", channel.read_text())
    require('automatch=IOServiceMatching("NativeAdrenoGpuPublished");' in channel_source and
            'IOServiceGetMatchingService(kIOMainPortDefault,match)' in channel_source,
            "xMetal provider selection changed. Review this probe before using its result.")
    inputs = {channel.name: digest(channel)}
    for module in modules:
        binary = out / (module + ".o")
        run("xcrun", "--sdk", "iphoneos", "clang++", *flags, "-std=c++17",
            "-O2", "-Wall", "-Wextra", "-Werror", "-c", src/(module+".mm"), "-o", binary)
        phone_audit(binary)
        inputs.update({p.name: digest(p) for p in (src/(module+".h"),src/(module+".mm"))})
        for line in run("xcrun", "nm", "-j", binary).splitlines():
            match = re.fullmatch(r"-\[(xMetal\w+)(?:\(\w+\))? (\S+)\]", line)
            if match:
                emitted.setdefault(match[1], set()).add(match[2])
    coverage = {"xMetal" + n: audit_class(n, methods, bases, emitted) for n in names}
    if options.render:
        require("renderCommandEncoderWithDescriptor:" in methods["xMetalCommandBuffer"] and
                "newRenderPipelineStateWithDescriptor:error:" in methods["xMetalDevice"],
                "render categories not visited")
    for name, row in coverage.items():
        print(f"{name:<26} {row['emittedWithMatchingRequiredEncoding']:3}/{row['required']:<3} required, "
              f"{len(row['optional'])} optional, {len(row['mismatchedEncoding'])} incompatible")
    partial = any(row["missingRequired"] or row["differentDeclaredTypes"] or
                  not row["directPublicConformance"] for row in coverage.values())
    bad = any(row["missingClientImplementation"] or row["mismatchedEncoding"] for row in coverage.values())
    report = dict(target=TARGET, sdk=Path(sdk).name, sdkVersion=run("xcrun", "--sdk", "iphoneos", "--show-sdk-version"),
                  sourceSHA256=inputs, interfaces=coverage,
                  publicMetalFunctions=functions, crossCheckedDirectSelectors=direct,
                  relatedProtocolRequirements=related, publicProtocolCoverageIncomplete=partial,
                  probe=link_probe(out, options.probe_host),
                  limitation="A matching Objective-C encoding does not establish behavior, conformance or plugin discovery.")
    (out/"entry.json").write_text(json.dumps(report, indent=2)+"\n")
    print("Coverage incomplete." if partial else "All selected declarations checked.")
    print("Probe", json.dumps(report["probe"], sort_keys=True))
    if bad:
        print("Declared xMetal method missing from object or matching selector with incompatible ABI.", file=sys.stderr)
        return 1
    return 2 if options.require_coverage and partial else 0


if __name__ == "__main__":
    sys.exit(main())
