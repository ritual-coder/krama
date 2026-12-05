import Foundation
import TreeSitter
import TreeSitterGLSL

/// GLSL colouring for the code editor (KRAMA_SPEC.md Phase 3 step 7): Tree-sitter parses the
/// text with the GLSL grammar and the grammar's own highlight rules say what each part is.
///
/// shortcut: parses the whole text on every change (shaders are small; Tree-sitter can
/// re-parse only the edited part, worth it once files reach thousands of lines).
public final class GLSLHighlighter {
    public enum Kind: Sendable, Equatable { case keyword, type, function, number, string, comment, constant }

    private let parser: OpaquePointer
    private let query: OpaquePointer
    /// Each capture name of the rules as a kind (nil: plain text, like operators and variables).
    private let kinds: [Kind?]
    private let variable: UInt32?

    public init() throws {
        guard let parser = ts_parser_new() else { throw HighlightError("Tree-sitter could not start") }
        ts_parser_set_language(parser, tree_sitter_glsl())
        var offset: UInt32 = 0
        var problem = TSQueryErrorNone
        guard let query = Self.rules.withCString({ ts_query_new(tree_sitter_glsl(), $0, UInt32(strlen($0)), &offset, &problem) }) else {
            ts_parser_delete(parser)
            throw HighlightError("the GLSL highlight rules do not fit the grammar (at \(offset))")
        }
        self.parser = parser; self.query = query
        let names = (0..<ts_query_capture_count(query)).map { id -> String in
            var length: UInt32 = 0
            return String(cString: ts_query_capture_name_for_id(query, id, &length))
        }
        kinds = names.map(Self.kind)
        variable = names.firstIndex(of: "variable").map(UInt32.init)
    }

    deinit {
        ts_query_delete(query)
        ts_parser_delete(parser)
    }

    /// Metal Shading Language keywords and vector/matrix/resource types that are not in GLSL 4.5.
    private static let metalKeywords: Set<String> = [
        "vertex", "fragment", "kernel", "constant", "device", "threadgroup", "thread",
        "using", "namespace", "metal", "stage_in", "position", "buffer", "texture", "sampler",
    ]
    private static let metalTypes: Set<String> = [
        "half", "half2", "half3", "half4", "float2", "float3", "float4",
        "float2x2", "float3x3", "float4x4", "int2", "int3", "int4",
        "uint", "uint2", "uint3", "uint4", "bool2", "bool3", "bool4",
        "short", "ushort", "uchar", "char",
        "texture1d", "texture2d", "texture3d", "texturecube", "depth2d",
        "KramaInfo", "KramaSettings",
    ]

    /// The coloured parts of `text`, as UTF-16 ranges (NSString / NSTextView offsets).
    public func spans(_ text: String) -> [(range: NSRange, kind: Kind)] {
        let units = Array(text.utf16)
        guard let tree = units.withUnsafeBytes({ bytes in
            ts_parser_parse_string_encoding(parser, nil, bytes.baseAddress?.assumingMemoryBound(to: CChar.self),
                                            UInt32(bytes.count), TSInputEncodingUTF16LE)
        }) else { return [] }
        defer { ts_tree_delete(tree) }
        let cursor = ts_query_cursor_new()
        defer { ts_query_cursor_delete(cursor) }
        ts_query_cursor_exec(cursor, query, ts_tree_root_node(tree))
        var out: [(NSRange, Kind)] = []
        var claimed = Set<Int>()  // the first rule that names a node wins, as in Tree-sitter's own highlighter
        var match = TSQueryMatch()
        var index: UInt32 = 0
        while ts_query_cursor_next_capture(cursor, &match, &index) {
            let capture = match.captures[Int(index)]
            let start = Int(ts_node_start_byte(capture.node) / 2), end = Int(ts_node_end_byte(capture.node) / 2)
            guard end > start, claimed.insert(start << 32 | end).inserted else { continue }
            var kind = kinds[Int(capture.index)]
            if capture.index == variable || kind == .type {  // predicates & Metal Shading Language extensions
                let name = String(decoding: units[start..<end], as: UTF16.self)
                if Self.metalKeywords.contains(name) {
                    kind = .keyword
                } else if Self.metalTypes.contains(name) {
                    kind = .type
                } else if capture.index == variable,
                          name.hasPrefix("gl_") || (name.first?.isUppercase == true && name.allSatisfy { $0.isUppercase || $0.isNumber || $0 == "_" }) {
                    kind = .constant
                }
            }
            if let kind { out.append((NSRange(location: start, length: end - start), kind)) }
        }
        return out
    }

    private static func kind(_ capture: String) -> Kind? {
        switch capture.split(separator: ".").first ?? "" {
        case "keyword", "label": return .keyword
        case "type": return .type
        case "function": return .function
        case "number": return .number
        case "string": return .string
        case "comment": return .comment
        case "constant": return .constant
        default: return nil
        }
    }

    /// The grammar's queries/highlights.scm (Vendor/tree-sitter-glsl), without its two rules
    /// that need predicates (all-capitals names and `gl_` names), which `spans` applies itself.
    static let rules = ##"""
"break" @keyword
"case" @keyword
"const" @keyword
"continue" @keyword
"default" @keyword
"do" @keyword
"else" @keyword
"enum" @keyword
"extern" @keyword
"for" @keyword
"if" @keyword
"inline" @keyword
"return" @keyword
"sizeof" @keyword
"static" @keyword
"struct" @keyword
"switch" @keyword
"typedef" @keyword
"union" @keyword
"volatile" @keyword
"while" @keyword

"#define" @keyword
"#elif" @keyword
"#else" @keyword
"#endif" @keyword
"#if" @keyword
"#ifdef" @keyword
"#ifndef" @keyword
"#include" @keyword
(preproc_directive) @keyword

"--" @operator
"-" @operator
"-=" @operator
"->" @operator
"=" @operator
"!=" @operator
"*" @operator
"&" @operator
"&&" @operator
"+" @operator
"++" @operator
"+=" @operator
"<" @operator
"==" @operator
">" @operator
"||" @operator

"." @delimiter
";" @delimiter

(string_literal) @string
(system_lib_string) @string

(null) @constant
(number_literal) @number
(char_literal) @number

(call_expression
  function: (identifier) @function)
(call_expression
  function: (field_expression
    field: (field_identifier) @function))
(function_declarator
  declarator: (identifier) @function)
(preproc_function_def
  name: (identifier) @function.special)

(field_identifier) @property
(statement_identifier) @label
(type_identifier) @type
(primitive_type) @type
(sized_type_specifier) @type


(identifier) @variable

(comment) @comment
; inherits: c
[
  "in"
  "out"
  "inout"
  "uniform"
  "shared"
  "layout"
  "attribute"
  "varying"
  "buffer"
  "coherent"
  "readonly"
  "writeonly"
  "precision"
  "highp"
  "mediump"
  "lowp"
  "centroid"
  "sample"
  "patch"
  "smooth"
  "flat"
  "noperspective"
  "invariant"
  "precise"
] @type.qualifier

"subroutine" @keyword.function

(extension_storage_class) @keyword.storage

"""##
}

public struct HighlightError: Error, CustomStringConvertible {
    public let description: String
    init(_ description: String) { self.description = description }
}
