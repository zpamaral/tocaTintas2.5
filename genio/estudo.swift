//
//  estudo.swift
//
//  O estudo por conta dela: lê os artigos da Wikipédia sobre os estilos de jazz e de
//  fado e segue só as obras que eles citam, um salto e mais nenhum. O que estiver
//  aberto vai para a estante (genio/livros/Estudo) com autor, ano e origem, e lê-se
//  como os livros; apagá-lo é fazê-la esquecer, e não o torna a buscar.
//
//  Com boas maneiras: diz quem é, pede uma coisa de cada vez, cumpre o robots.txt e
//  não insiste onde a recusam. Não contorna pagamentos nem empréstimos: para os
//  artigos com DOI pergunta à Unpaywall se há cópia legal aberta.
//

import Foundation
import PDFKit

private func palavras(_ t: String) -> String {
    t.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ")
}

struct ObraCitada: Codable {
    var chave = "", autor = "", titulo = "", ano = "", doi = "", estilo = "", enderecos: [String] = []
    var estado = "por ler", porque = "", ficheiro = "", quando = ""
}
struct RegistoDoEstudo: Codable { var artigos: [String: String] = [:], obras: [ObraCitada] = [] }

final class Estudo {
    static let estilos = [("en", "Hard_bop"), ("pt", "Fado"), ("en", "Bebop"), ("en", "Modal_jazz"), ("en", "Cool_jazz"), ("en", "Soul_jazz"), ("en", "Post-bop"), ("en", "Fado"), ("en", "Free_jazz"), ("en", "Swing_music"), ("en", "Jazz")]
    // Catálogos, lojas, livros de empréstimo e o que é pago ou não quer visitas de programas.
    static let fora = "(^|\\.)(pitchfork\\.com|allmusic\\.com|google\\.[a-z.]+|worldcat\\.org|archive\\.org|amazon\\.[a-z.]+|jstor\\.org|loc\\.gov|viaf\\.org|youtube\\.com|youtu\\.be|discogs\\.com|wikipedia\\.org|wikimedia\\.org|wiktionary\\.org|toolforge\\.org|wmflabs\\.org|semanticscholar\\.org|proquest\\.com|nytimes\\.com|wsj\\.com|oxfordmusiconline\\.com|doi\\.org|d-nb\\.info|bnf\\.fr|bne\\.es|nkp\\.cz|nli\\.org\\.il|bn\\.org\\.pl|yale\\.edu|capes\\.gov\\.br|spotify\\.com|apple\\.com|facebook\\.com|x\\.com|twitter\\.com|imdb\\.com|masterclass\\.com|splice\\.com)$"
    static let musica = "\\b(jazz|bebop|bop|blues|swing|fado|fados|fadistas?|guitarra)\\b"

    let pasta: URL, registo: URL, quem: String, contacto: String
    var r = RegistoDoEstudo(), ultimo: [String: Date] = [:], regras: [String: [(Bool, String)]?] = [:], recusaram = Set<String>()
    lazy var rede: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil; c.httpShouldSetCookies = false; c.timeoutIntervalForRequest = 20; c.timeoutIntervalForResource = 90; c.httpMaximumConnectionsPerHost = 1
        return URLSession(configuration: c)
    }()

    init?(_ raiz: URL) {
        guard let q = Cerebro.quemPede, let c = q.firstMatch(of: #/\(([^)]+)\)/#) else { return nil }
        quem = q; contacto = String(c.1)
        pasta = raiz.appending(path: "livros/Estudo"); registo = raiz.appending(path: "estudo.json")
        if let d = try? Data(contentsOf: registo) {
            // Um registo que não se lê não se deita fora: sem ele, ia buscar outra vez o que o ZP apagou.
            guard let x = try? JSONDecoder().decode(RegistoDoEstudo.self, from: d) else { aviso("estudo: não percebo \(registo.path)"); return nil }
            r = x
        }
    }
    func guardar() {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes, .sortedKeys]
        try? FileManager.default.createDirectory(at: pasta, withIntermediateDirectories: true)
        if let d = try? e.encode(r) { try? d.write(to: registo, options: .atomic) }
    }

    // MARK: A rede, com vagar

    enum Resposta { case veio(Data, String, URL), recusa(Int), falha(String) }

    func pedir(_ u: URL, semRegras: Bool = false) async -> Resposta {
        guard let h = u.host()?.lowercased(), ["http", "https"].contains(u.scheme ?? "") else { return .falha("endereço estranho") }
        if recusaram.contains(h) { return .recusa(0) }
        if !semRegras, !(await deixam(u)) { return .recusa(-1) }
        let falta = (h.hasSuffix("wikipedia.org") ? 2 : 5) - Date().timeIntervalSince(ultimo[h] ?? .distantPast)
        if falta > 0 { try? await Task.sleep(for: .seconds(falta)) }
        ultimo[h] = Date()
        var p = URLRequest(url: u); p.setValue(quem, forHTTPHeaderField: "User-Agent")
        do {
            let (d, x) = try await rede.data(for: p)
            guard let x = x as? HTTPURLResponse else { return .falha("sem resposta") }
            if [401, 402, 403, 429, 451].contains(x.statusCode) { if !semRegras { recusaram.insert(h) }; return .recusa(x.statusCode) }
            if x.statusCode != 200 { return .falha("\(x.statusCode)") }
            // Encaminhado para outra casa, valem as regras dessa.
            let fim = x.url ?? u
            if !semRegras, let o = fim.host()?.lowercased(), o != h {
                if o.range(of: Self.fora, options: .regularExpression) != nil { return .falha("levou a \(o)") }
                if !(await deixam(fim)) { return .recusa(-1) }
            }
            return .veio(d, (x.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased(), fim)
        } catch { return .falha((error as? URLError).map { "rede \($0.code.rawValue)" } ?? "rede") }
    }

    // robots.txt: sem ficheiro, pode-se; se não o mostram, não se entra.
    func deixam(_ u: URL) async -> Bool {
        guard let h = u.host()?.lowercased() else { return false }
        if regras[h] == nil {
            switch await pedir(URL(string: "\(u.scheme ?? "https")://\(h)/robots.txt")!, semRegras: true) {
            case .veio(let d, let tipo, _): regras[h] = .some(tipo.contains("html") ? [] : Self.regrasDe(String(decoding: d.prefix(500_000), as: UTF8.self)))
            case .falha(let p): regras[h] = ["404", "410"].contains(p) ? .some([]) : .some(nil)
            case .recusa: regras[h] = .some(nil)
            }
        }
        guard case .some(.some(let l)) = regras[h] else { return false }
        let c = URLComponents(url: u, resolvingAgainstBaseURL: false)
        return Self.passa((c?.percentEncodedPath.isEmpty == false ? c!.percentEncodedPath : "/") + (c?.percentEncodedQuery.map { "?" + $0 } ?? ""), l)
    }
    // As regras do grupo da Joana, se houver; senão, as de toda a gente.
    static func regrasDe(_ t: String) -> [(Bool, String)] {
        var nossas: [(Bool, String)] = [], todas: [(Bool, String)] = [], eNosso = false, eTodos = false, haNosso = false, nomes = true
        for cru in t.components(separatedBy: .newlines) {
            let l = cru.prefix { $0 != "#" }; guard let d = l.firstIndex(of: ":") else { continue }
            let k = l[..<d].trimmingCharacters(in: .whitespaces).lowercased(), v = l[l.index(after: d)...].trimmingCharacters(in: .whitespaces)
            if k == "user-agent" {
                if !nomes { eNosso = false; eTodos = false; nomes = true }
                if v == "*" { eTodos = true } else if v.lowercased() == "joanabot" { eNosso = true; haNosso = true }
            } else if k == "allow" || k == "disallow" {
                nomes = false
                if v.isEmpty { continue }
                if eNosso { nossas.append((k == "allow", v)) }
                if eTodos { todas.append((k == "allow", v)) }
            }
        }
        return haNosso ? nossas : todas
    }
    static func passa(_ caminho: String, _ l: [(Bool, String)]) -> Bool {
        var melhor = (-1, true)
        for (sim, padrao) in l {
            var e = NSRegularExpression.escapedPattern(for: padrao).replacingOccurrences(of: "\\*", with: ".*")
            if e.hasSuffix("\\$") { e = e.dropLast(2) + "$" }
            guard caminho.range(of: "^" + e, options: .regularExpression) != nil else { continue }
            if padrao.count > melhor.0 || (padrao.count == melhor.0 && sim) { melhor = (padrao.count, sim) }
        }
        return melhor.1
    }

    // MARK: O que os artigos citam

    static func semEtiquetas(_ h: String) -> String {
        let t = h.replacingOccurrences(of: "<(style|script)[\\s\\S]*?</\\1>|<[^>]+>", with: "", options: .regularExpression)
        return entidades(t).replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
    }
    static func entidades(_ s: String) -> String {
        var t = s
        for (a, b) in [("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&nbsp;", " "), ("&#160;", " "), ("&#39;", "’"), ("&#32;", " ")] { t = t.replacingOccurrences(of: a, with: b) }
        return t.replacing(#/&#(x?)([0-9A-Fa-f]{1,6});/#) { m in UInt32(m.2, radix: m.1.isEmpty ? 10 : 16).flatMap(Unicode.Scalar.init).map { String(Character($0)) } ?? "" }.replacingOccurrences(of: "&amp;", with: "&")
    }
    // A Wikipédia escreve cada citação também para programas (COinS): daí vêm o autor, o título e o ano.
    static func obras(_ html: String, _ estilo: String) -> [ObraCitada] {
        var l: [ObraCitada] = []
        for m in html.matches(of: #/<cite\b[^>]*>([\s\S]*?)<\/cite>\s*(?:<span[^>]*?title="([^"]*)")?/#) {
            var o = ObraCitada(); o.estilo = estilo
            var campos: [String: String] = [:]
            for c in entidades(String(m.2 ?? "")).split(separator: "&") {
                let kv = c.split(separator: "=", maxSplits: 1).map { ($0.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? "").trimmingCharacters(in: .whitespaces) }
                if kv.count == 2, campos[kv[0]] == nil { campos[kv[0]] = kv[1] }
            }
            o.titulo = campos["rft.atitle"] ?? campos["rft.btitle"] ?? campos["rft.title"] ?? ""
            // «Fraser, Al» e «Gillespie, Dizzy»: o primeiro, e com o nome por ordem.
            if let a = campos["rft.aulast"] { o.autor = [campos["rft.aufirst"] ?? "", a].filter { !$0.isEmpty }.joined(separator: " ") }
            else if let a = campos["rft.au"] { let p = a.components(separatedBy: ", "); o.autor = p.count == 2 ? p[1] + " " + p[0] : a }
            o.ano = (campos["rft.date"] ?? "").firstMatch(of: #/(1[5-9]|20)\d\d/#).map { String($0.0) } ?? ""
            let ligacoes = m.1.matches(of: #/href="([^"]+)"/#).map { entidades(String($0.1)) }.map { $0.hasPrefix("//") ? "https:" + $0 : $0 }.filter { $0.hasPrefix("http") }
            o.doi = ligacoes.compactMap { $0.firstMatch(of: #/doi\.org\/(10\..+)$/#).map { String($0.1).removingPercentEncoding ?? "" } }.first ?? ""
            o.enderecos = ligacoes.filter { e in
                // A cópia do Arquivo da Internet serve quando o original já não existe; os livros de empréstimo, não.
                if e.contains("://web.archive.org/web/") { return e.range(of: fora.replacingOccurrences(of: "$", with: "/").replacingOccurrences(of: "(^|\\.)", with: "https?://(?:[^/]*\\.)?"), options: .regularExpression, range: e.index(e.startIndex, offsetBy: 24)..<e.endIndex) == nil }
                guard let h = URL(string: e)?.host()?.lowercased() else { return false }
                return h.range(of: fora, options: .regularExpression) == nil
            }.sorted { !$0.contains("web.archive.org") && $1.contains("web.archive.org") }
            if palavras(o.titulo).count < 5 || (o.enderecos.isEmpty && o.doi.isEmpty) { continue }
            o.chave = palavras(o.titulo)
            if !l.contains(where: { $0.chave == o.chave }) { l.append(o) }
        }
        return l
    }

    // MARK: O que se guarda

    static func nomeDoFicheiro(_ o: ObraCitada) -> String {
        let t = o.titulo.replacingOccurrences(of: "[\"“”]", with: "", options: .regularExpression).replacingOccurrences(of: "/", with: "∕").replacingOccurrences(of: ":", with: " —").replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        let a = o.autor.replacingOccurrences(of: "[/:,]", with: " ", options: .regularExpression)
        return (a.isEmpty ? "" : a + ", ") + t.prefix(110).trimmingCharacters(in: .whitespaces) + (o.ano.isEmpty ? "" : " (\(o.ano))")
    }
    // É mesmo a obra citada, e fala de música? As palavras do título têm de lá estar.
    static func condiz(_ o: ObraCitada, _ texto: String) -> Bool {
        let la = Set(palavras(texto).components(separatedBy: " ")), t = Set(palavras(o.titulo).components(separatedBy: " ").filter { $0.count > 3 })
        let ha = t.filter { la.contains($0) }.count
        return (t.isEmpty || Double(ha) >= 0.6 * Double(t.count)) && texto.matches(of: try! Regex(musica).ignoresCase()).count >= 5
    }
    static func prosa(_ d: Data, _ tipo: String) -> String {
        let cabeca = String(decoding: d.prefix(3000), as: UTF8.self).lowercased()
        let velho = (tipo + cabeca).range(of: "charset=[\"']?(iso-8859|windows-125)", options: .regularExpression) != nil
        let t = velho ? String(data: d, encoding: .windowsCP1252) ?? "" : String(decoding: d, as: UTF8.self)
        let ascii = t.replacingOccurrences(of: "<!--[\\s\\S]*?-->|<(script|style|noscript|svg)\\b[\\s\\S]*?</\\1>", with: "", options: [.regularExpression, .caseInsensitive]).unicodeScalars.reduce(into: "") { $0 += $1.isASCII ? String($1) : "&#\($1.value);" }
        guard let x = try? XMLDocument(data: Data(ascii.utf8), options: [.documentTidyHTML]) else { return "" }
        func nos(_ p: String, _ em: XMLNode) -> [XMLNode] { (try? em.nodes(forXPath: p)) ?? [] }
        func paragrafos(_ n: XMLNode) -> [String] {
            nos(".//p[not(ancestor::footer or ancestor::nav or ancestor::aside or ancestor::form)]", n).map { ($0.stringValue ?? "").replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces) }.filter { $0.count > 60 }
        }
        // O maior dos artigos da página; se não os houver, a página.
        let p = nos("//article|//main", x).map(paragrafos).max { $0.joined().count < $1.joined().count } ?? []
        let q = p.joined().count > 2000 ? p : paragrafos(x)
        var vistos = Set<String>()
        return q.filter { vistos.insert($0).inserted }.joined(separator: "\n\n")
    }
    func escreverTexto(_ nome: String, titulo: String, autor: String, ano: String, nota: String, _ t: String) -> Bool {
        try? FileManager.default.createDirectory(at: pasta, withIntermediateDirectories: true)
        let c = ["Título: \(titulo)"] + (autor.isEmpty ? [] : ["Autor: \(autor)"]) + (ano.isEmpty ? [] : ["Ano: \(ano)"])
        return (try? (c.joined(separator: "\n") + "\n\n\(nota)\n\n" + t + "\n").write(to: pasta.appending(path: nome), atomically: true, encoding: .utf8)) != nil
    }

    func buscar(_ o: inout ObraCitada) async {
        var enderecos = o.enderecos, motivos: [String] = [], recusas = 0
        if !o.doi.isEmpty {
            var ok = CharacterSet.urlPathAllowed; ok.remove(charactersIn: "?#;")
            var c = URLComponents(string: "https://api.unpaywall.org/v2/" + (o.doi.addingPercentEncoding(withAllowedCharacters: ok) ?? "")); c?.queryItems = [URLQueryItem(name: "email", value: contacto)]
            if let u = c?.url, case .veio(let d, _, _) = await pedir(u, semRegras: true), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                let l = (j["oa_locations"] as? [[String: Any]] ?? []).compactMap { $0["url_for_pdf"] as? String }
                enderecos = l + enderecos
                motivos.append(l.isEmpty ? "sem cópia aberta na Unpaywall" : "\(l.count) na Unpaywall")
            } else { motivos.append("a Unpaywall não respondeu") }
        }
        o.quando = iso.string(from: Date()); o.estado = "fechada"
        for e in enderecos.prefix(5) {
            guard let u = URL(string: e) else { continue }
            if recusas > 0, e.contains("web.archive.org") { continue }   // quem não quer a visita também não a quer por portas travessas
            let casa = u.host() ?? ""
            switch await pedir(u) {
            case .recusa(let n): recusas += 1; motivos.append("\(casa) " + (n == -1 ? "não quer programas" : n == 0 ? "já tinha recusado" : "recusou (\(n))"))
            case .falha(let p): motivos.append("\(casa): \(p)")
            case .veio(let d, let tipo, let fim):
                let nome = Self.nomeDoFicheiro(o)
                if tipo.contains("pdf") || d.prefix(5) == Data("%PDF-".utf8) {
                    guard let p = PDFDocument(data: d), !p.isLocked, (2...700).contains(p.pageCount) else { motivos.append("\(casa): PDF que não serve"); continue }
                    let t = (0..<min(p.pageCount, 12)).compactMap { p.page(at: $0)?.string }.joined(separator: " ")
                    // Um só de imagens não se confere aqui: fica o que o título disser.
                    guard t.count > 1500 ? Self.condiz(o, t) : o.titulo.range(of: Self.musica, options: [.regularExpression, .caseInsensitive]) != nil else { motivos.append("\(casa): não condiz"); continue }
                    try? FileManager.default.createDirectory(at: pasta, withIntermediateDirectories: true)
                    guard (try? d.write(to: pasta.appending(path: nome + ".pdf"), options: .atomic)) != nil else { continue }
                    o.estado = "lida"; o.ficheiro = nome + ".pdf"; o.porque = "\(fim.absoluteString), \(p.pageCount) páginas"; return
                }
                guard tipo.contains("html") else { motivos.append("\(casa): \(tipo)"); continue }
                let t = Self.prosa(d, tipo)
                if t.count < 1500 { motivos.append("\(casa): só \(t.count) letras"); continue }
                guard Self.condiz(o, t + " " + o.titulo) else { motivos.append("\(casa): não condiz"); continue }
                let nota = "De \(fim.absoluteString), lido em \(o.quando.prefix(10)). Apagar este ficheiro faz com que a Joana o esqueça."
                if escreverTexto(nome + ".txt", titulo: o.titulo, autor: o.autor, ano: o.ano, nota: nota, t) { o.estado = "lida"; o.ficheiro = nome + ".txt"; o.porque = "\(fim.absoluteString), \(t.count) letras"; return }
            }
        }
        if recusas > 0 { o.estado = "recusada" }
        else if motivos.contains(where: { $0.contains("rede ") }) { o.estado = "falhou" }
        o.porque = motivos.joined(separator: "; ")
    }

    // MARK: Sozinha, de meia em meia hora

    func estudar(artigos: Int, obras: Int, limite: Date) async -> Int32 {
        var fila = Self.estilos.filter { r.artigos["\($0.0):\($0.1)"] == nil }
        for (l, t) in fila.prefix(artigos) where Date() < limite {
            guard case .veio(let d, _, _) = await pedir(URL(string: "https://\(l).wikipedia.org/wiki/\(t)")!), let p = Wiki.ler(d), !p.prosa.isEmpty else { print("estudo: não li \(l):\(t)"); return 0 }
            let nome = p.titulo.isEmpty ? t : p.titulo, ano = String(iso.string(from: Date()).prefix(4))
            var s = "", b: [String] = []
            for (h, x) in p.prosa { if h != s, !h.isEmpty { s = h; b.append("— \(h) —") }; b.append(x) }
            _ = escreverTexto("Wikipédia (\(l)), \(nome).txt", titulo: nome, autor: "Wikipédia", ano: ano, nota: "De \(p.endereco), com a licença CC BY-SA 4.0. Apagar este ficheiro faz com que a Joana o esqueça.", b.joined(separator: "\n\n"))
            let novas = Self.obras(String(decoding: d, as: UTF8.self), nome).filter { n in !r.obras.contains { $0.chave == n.chave } }
            r.obras += novas; r.artigos["\(l):\(t)"] = iso.string(from: Date()); guardar()
            print("estudo: li «\(nome)» (\(l)), que cita \(novas.count) obras por ver")
        }
        fila = Self.estilos.filter { r.artigos["\($0.0):\($0.1)"] == nil }
        // As que já estão na estante, postas pelo ZP, não se vão buscar.
        let la = ((FileManager.default.enumerator(atPath: pasta.deletingLastPathComponent().path)?.allObjects as? [String]) ?? []).map { " " + palavras(($0 as NSString).lastPathComponent) + " " }
        var feitas = 0
        for k in r.obras.indices where r.obras[k].estado == "por ler" && feitas < obras && Date() < limite {
            let curto = palavras(r.obras[k].titulo.components(separatedBy: ":")[0])
            if curto.contains(" "), la.contains(where: { $0.contains(" \(curto) ") && (r.obras[k].autor.isEmpty || $0.contains(" " + palavras(r.obras[k].autor).split(separator: " ").last! + " ")) }) { r.obras[k].estado = "já cá estava"; guardar(); continue }
            feitas += 1
            await buscar(&r.obras[k]); guardar()
            print("estudo: \(r.obras[k].estado) — \(Self.nomeDoFicheiro(r.obras[k])) — \(r.obras[k].porque)")
        }
        let faltam = r.obras.filter { $0.estado == "por ler" }.count
        print("estudo: \(fila.count) artigos e \(faltam) obras por ver")
        return fila.isEmpty && faltam == 0 ? 3 : 0
    }
}

// genio bibliografias PASTA [--para PASTA] [--artigos N] [--quantos N] [--segundos N]
func bibliografias() async -> Int32 {
    guard let e = Estudo(opcaoDeTexto("--para").map { URL(filePath: $0) } ?? minha) else { print("estudo: falta o contacto em genio/contacto.txt, ou o registo está estragado"); return 3 }
    return await e.estudar(artigos: opcao("--artigos", 1), obras: opcao("--quantos", 6), limite: Date() + Double(opcao("--segundos", 900)))
}
