// Turns the user guide into a page the app can open: swift guide.swift <in.md> <out.html>
// Knows only what the guide uses: headings, lists, tables, bold and code.
import Foundation

let lines = try String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8).components(separatedBy: "\n")
func inline(_ s: String) -> String {
    var o = s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
    o = o.replacingOccurrences(of: #"\*\*(.+?)\*\*"#, with: "<b>$1</b>", options: .regularExpression)
    return o.replacingOccurrences(of: "`(.+?)`", with: "<code>$1</code>", options: .regularExpression)
}
var out: [String] = [], open: String?
func block(_ tag: String?) {
    guard tag != open else { return }
    if let open { out.append("</\(open)>") }
    if let tag { out.append("<\(tag)>") }
    open = tag
}
for line in lines {
    if line.hasPrefix("#") {
        block(nil)
        let level = line.prefix { $0 == "#" }.count
        out.append("<h\(level)>\(inline(String(line.dropFirst(level + 1))))</h\(level)>")
    } else if line.hasPrefix("- ") {
        block("ul")
        out.append("<li>\(inline(String(line.dropFirst(2))))</li>")
    } else if let dot = line.range(of: #"^\d+\. "#, options: .regularExpression) {
        block("ol")
        out.append("<li>\(inline(String(line[dot.upperBound...])))</li>")
    } else if line.hasPrefix("|") {
        if line.hasPrefix("|--") { continue }
        let cell = open == "table" ? "td" : "th"
        block("table")
        let cells = line.split(separator: "|").map { "<\(cell)>\(inline($0.trimmingCharacters(in: .whitespaces)))</\(cell)>" }
        out.append("<tr>\(cells.joined())</tr>")
    } else {
        block(nil)
        if !line.isEmpty { out.append("<p>\(inline(line))</p>") }
    }
}
block(nil)
let style = """
    :root{color-scheme:light dark}body{font:15px/1.55 -apple-system,sans-serif;max-width:680px;margin:40px auto;padding:0 20px}
    table{border-collapse:collapse;width:100%}td,th{text-align:left;padding:7px 10px;border-bottom:1px solid #8884}td:first-child{white-space:nowrap}
    h2{margin-top:32px}code{font-size:13px;background:#8882;padding:1px 5px;border-radius:4px}
    """
let page =
    "<!DOCTYPE html><html lang=\"en\"><meta charset=\"utf-8\"><title>Widefield guide</title><style>\(style)</style><body>\(out.joined(separator: "\n"))</body></html>"
try page.write(toFile: CommandLine.arguments[2], atomically: true, encoding: .utf8)
