// A Wikipédia da Joana. Percorre-a sozinha, de meia em meia hora, mas só atrás dos artistas
// da fonoteca, e nenhuma página entra sem provar que é de um músico e que é o
// mesmo que o ZP tem: as «Ride» e os «Pixies» do mundo não são todos bandas.
// Cada artista fica num ficheiro em genio/wikipedia, com os discos e o texto;
// apagá-lo é fazê-la esquecer. Consulta-os na conversa, abaixo do que o ZP disse
// e dos livros, e nada do que lá lê passa a facto dele.
//
// Regras da Wikimedia (wikitech.wikimedia.org/wiki/Robot_policy): só /wiki/Título,
// um pedido de cada vez e com vagar, quem somos no User-Agent, com contacto, e
// parar quando mandarem parar. O contacto está em genio/contacto.txt; sem ele, não sai.

import Foundation
import SQLite3

let pastaDaWikipedia = minha.appending(path: "wikipedia")
struct DiscoDaWiki { var ano: String, titulo: String, seccao: String }
struct PaginaDaWiki {
    var titulo = "", endereco = "", categorias = "", prosa: [(String, String)] = [], discos: [DiscoDaWiki] = []
    var discografias: [String] = [], outras: [String] = []   // a página só com os discos; as que podem ser quem se procura
    var abertura: String { prosa.first { $0.1.count > 60 }?.1 ?? "" }
}

enum Wiki {
    static let papeis = "cantora?|cantautora?|fadista|vocalista|banda|grupo|duo|dupla|trio|quarteto|quinteto|conjunto|músic[oa]|compositora?|guitarrista|violista|pianista|baixista|baterista|saxofonista|trompetista|rapper|DJ|produtora?|projec?to musical|orquestra|singers?|songwriter|vocalist|bands?|musicians?|group|supergroup|rappers?|producer|composer|guitarist|bassist|drummer|pianist|saxophonist|trumpeter|cellist|harpist|orchestra|collective|ensemble|project"
    static let outraCoisa = "álbum|album|canção|song|single|EP|filme|film|romance|novel|livro|book|série|series|festival|editora|label|personagem|character"
    static let semInteresse = "^(referências|references|notas|notes|ligações externas|external links|ver também|see also|bibliografia|bibliography|further reading|sources|fontes|citations|filmografia|filmography)"

    // «Busto - 1962», «1962: Busto», «Nowhere (1990)».
    static func disco(_ cru: String, _ seccao: String) -> DiscoDaWiki? {
        let l = cru.replacingOccurrences(of: "\\[[^\\]]*\\]", with: "", options: .regularExpression).replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        func limpo(_ s: Substring) -> String { String(s).trimmingCharacters(in: CharacterSet(charactersIn: " \"“”«»'.,;:–—-")) }
        var ano = "", t = "", nota = ""
        if let m = l.firstMatch(of: #/^\(?((?:19|20)\d\d(?:\/\d{2,4})?)\)?\s*[:–—-]\s*(.+)$/#) { ano = String(m.1); t = limpo(m.2) }
        else if let m = l.firstMatch(of: #/^(.+?)\s*[–—-]\s*((?:19|20)\d\d(?:\/\d{2,4})?)(?:\s*[–—-]\s*(.+))?$/#) { ano = String(m.2); t = limpo(m.1); nota = m.3.map { limpo($0) } ?? "" }
        else if let m = l.firstMatch(of: #/^(.+?)\s*\([^()]*?((?:19|20)\d\d)[^()]*\)/#) { ano = String(m.2); t = limpo(m.1) }
        if t.isEmpty || t.count > 100 { return nil }
        return DiscoDaWiki(ano: ano, titulo: t, seccao: seccao + (nota.isEmpty ? "" : ", " + nota))
    }

    static func ler(_ dados: Data) -> PaginaDaWiki? {
        // O Tidy do macOS toma o UTF-8 por Latin-1, diga a página o que disser: dão-se-lhe só letras ASCII.
        let ascii = String(decoding: dados, as: UTF8.self).replacingOccurrences(of: "<!--[\\s\\S]*?-->", with: "", options: .regularExpression).unicodeScalars.reduce(into: "") { $0 += $1.isASCII ? String($1) : "&#\($1.value);" }
        guard let d = try? XMLDocument(data: Data(ascii.utf8), options: [.documentTidyHTML]) else { return nil }
        func nos(_ x: String, _ em: XMLNode? = nil) -> [XMLNode] { (try? (em ?? d).nodes(forXPath: x)) ?? [] }
        func escrito(_ n: XMLNode) -> String { (n.stringValue ?? "").replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces) }
        func caminho(_ n: XMLNode) -> String? {
            guard let h = (n as? XMLElement)?.attribute(forName: "href")?.stringValue, let r = h.range(of: "/wiki/"), !h.contains("#"), !h.contains("?") else { return nil }
            let t = String(h[r.upperBound...]).removingPercentEncoding ?? ""
            // «Especial:» e companhia estão fechadas aos robôs, e não são artigos.
            return t.isEmpty || t.hasPrefix("List_of_") || t.hasPrefix("Lista_de_") || t.firstMatch(of: #/^\p{L}+:[^_]/#) != nil ? nil : t
        }
        guard let corpo = nos("//div[contains(@class,'mw-parser-output')]").max(by: { ($0.stringValue ?? "").count < ($1.stringValue ?? "").count }) else { return nil }
        var p = PaginaDaWiki()
        p.titulo = nos("//h1").first.map(escrito) ?? ""
        p.endereco = nos("//link[@rel='canonical']/@href").first?.stringValue ?? ""
        p.categorias = nos("//div[@id='mw-normal-catlinks']//li").map(escrito).joined(separator: " | ")
        let tudo = nos(".//a[@href]", corpo).compactMap(caminho)
        p.discografias = tudo.filter { $0.range(of: "^Discografia_d|_discography$", options: .regularExpression) != nil }
        p.outras = nos(".//*[contains(@class,'hatnote') or contains(@class,'dablink')]//a[@href]", corpo).compactMap(caminho)
        for n in nos(".//style|.//script|.//sup|.//*[contains(@class,'mw-editsection') or contains(@class,'navbox') or contains(@class,'hatnote') or contains(@class,'dablink') or contains(@class,'reflist') or contains(@class,'references') or contains(@class,'infobox') or contains(@class,'metadata') or contains(@class,'ambox') or @id='toc']", corpo) { n.detach() }
        for li in nos(".//li", corpo) where escrito(li).range(of: "\\b(\(papeis))\\b", options: [.regularExpression, .caseInsensitive]) != nil { if let c = nos(".//a[@href]", li).compactMap(caminho).first { p.outras.append(c) } }
        let soDiscos = p.titulo.range(of: "^Discografia d| discography$", options: [.regularExpression, .caseInsensitive]) != nil
        var h2 = "", h3 = "", corrente = "", vistos = Set<String>()
        for n in nos(".//h2|.//h3|.//h4|.//p|.//li|.//tr", corpo) {
            let t = escrito(n), nome = n.name?.lowercased() ?? ""
            if nome == "h2" { h2 = t; h3 = ""; corrente = ""; continue }
            if nome == "h3" || nome == "h4" { h3 = t; corrente = ""; continue }
            if t.isEmpty || h2.range(of: semInteresse, options: [.regularExpression, .caseInsensitive]) != nil { continue }
            let deDiscos = soDiscos || (h2 + " " + h3).range(of: "discogra|álbuns|albums|longas-duração", options: [.regularExpression, .caseInsensitive]) != nil
            if nome == "p" { if t.count > 60 { p.prosa.append((h3.isEmpty ? h2 : h2 + ": " + h3, t)) }; continue }
            if !deDiscos { continue }
            let seccao = h3.isEmpty ? (soDiscos ? h2 : "") : h3
            var x: DiscoDaWiki?
            if nome == "li" { if nos("ancestor::tr[th[@scope='row']]", n).isEmpty, nos("ancestor::li", n).isEmpty { x = disco(nos("./ul", n).isEmpty ? t : escrito(n.children?.first { !escrito($0).isEmpty } ?? n), seccao) } }
            else if !nos("./td", n).isEmpty {
                // Uma linha de tabela: o disco à cabeça, e o ano ao lado, ou numa linha de cima que o serve a várias.
                let celas = nos("./td|./th", n).map(escrito)
                if let a = celas.compactMap({ $0.wholeMatch(of: #/(?:\d{1,2} )?(?:\p{L}+ )?(?:\d{1,2}, )?((?:19|20)\d\d)/#).map { String($0.1) } }).first { corrente = a }   // «1990», «15 October 1990»
                let cabeca = nos("./th[@scope='row']", n).first { escrito($0).wholeMatch(of: #/(?:19|20)\d\d/#) == nil } ?? nos("./td//i", n).first
                let ano = t.firstMatch(of: #/(?:Released|Lançamento|Lançado(?: em)?)\s*:?[^0-9]*(?:\d{1,2}[^0-9]{1,16})?((?:19|20)\d\d)/#).map { String($0.1) } ?? corrente
                if let c = cabeca {
                    let titulo = escrito(c).replacingOccurrences(of: "\\s*\\((with|featuring|com) .*$", with: "", options: .regularExpression).trimmingCharacters(in: CharacterSet(charactersIn: " \"“”«»"))
                    if !titulo.isEmpty, titulo.count <= 100 { x = DiscoDaWiki(ano: ano, titulo: titulo, seccao: seccao) }
                }
            }
            if let x, !x.ano.isEmpty, vistos.insert(simples(x.titulo) + x.ano).inserted { p.discos.append(x) }
        }
        return p
    }

    // O que a primeira frase diz que é: «is the debut album by the band…» é um disco, e não a banda.
    static func eMusico(_ p: PaginaDaWiki) -> Bool {
        let a = p.abertura.prefix(420)
        guard let v = a.range(of: "\\b(é|foi|são|eram|era|foram|is|was|are|were)\\b", options: .regularExpression) else { return false }
        let resto = a[v.upperBound...]
        guard let papel = resto.range(of: "\\b(\(papeis))\\b", options: [.regularExpression, .caseInsensitive]) else { return false }
        if let o = resto.range(of: "\\b(\(outraCoisa))\\b", options: [.regularExpression, .caseInsensitive]), o.lowerBound < papel.lowerBound { return false }
        return p.categorias.range(of: "cantor|fadist|banda|músic|music|singer|band|rapper|grupo|group|guitarr|guitarist|pian|compos|songwriter|DJ|duos|trios", options: [.regularExpression, .caseInsensitive]) != nil
    }
}

extension Cerebro {
    func abrirWikipedia() {
        memoria.faz("CREATE TABLE IF NOT EXISTS wiki (artista TEXT PRIMARY KEY, nome TEXT NOT NULL, estado TEXT NOT NULL, titulo TEXT, endereco TEXT, quando TEXT NOT NULL) WITHOUT ROWID")
        memoria.faz("CREATE TABLE IF NOT EXISTS wiki_discos (artista TEXT NOT NULL, forma TEXT NOT NULL, titulo TEXT NOT NULL, ano TEXT NOT NULL, seccao TEXT NOT NULL)")
        memoria.faz("CREATE INDEX IF NOT EXISTS wiki_discos_artista ON wiki_discos (artista)")
        // O ficheiro que o ZP apagou está esquecido, e não se torna a ir buscar.
        var idos: [String] = []
        memoria.faz("SELECT artista, nome FROM wiki WHERE estado = 'lida'") { if !FileManager.default.fileExists(atPath: self.fichaDaWiki(texto($0, 1)).path) { idos.append(texto($0, 0)) } }
        for a in idos { memoria.faz("UPDATE wiki SET estado = 'esquecida' WHERE artista = ?", [a]); memoria.faz("DELETE FROM wiki_discos WHERE artista = ?", [a]) }
    }
    func fichaDaWiki(_ nome: String) -> URL { pastaDaWikipedia.appending(path: nome.replacingOccurrences(of: "/", with: "∕").replacingOccurrences(of: ":", with: " ") + ".txt") }
    static let quemPede: String? = (try? String(contentsOf: minha.appending(path: "contacto.txt"), encoding: .utf8))?.components(separatedBy: .newlines).first.map { $0.trimmingCharacters(in: .whitespaces) }.flatMap { $0.count > 5 ? "JoanaBot/1.0 (\($0)) leitor pessoal, uma pagina de cada vez" : nil }
    static let rede: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil; c.httpShouldSetCookies = false; c.timeoutIntervalForRequest = 15; c.httpMaximumConnectionsPerHost = 1
        return URLSession(configuration: c)
    }()
    enum FalhaDaWiki: Error { case parar }   // mandaram parar, ou não há rede

    func pagina(_ titulo: String, _ lingua: String) async throws -> PaginaDaWiki? {
        guard let quem = Self.quemPede else { throw FalhaDaWiki.parar }
        var ok = CharacterSet.urlPathAllowed; ok.remove(charactersIn: "?#;")
        guard let t = titulo.replacingOccurrences(of: " ", with: "_").addingPercentEncoding(withAllowedCharacters: ok), let u = URL(string: "https://\(lingua).wikipedia.org/wiki/\(t)") else { return nil }
        let falta = 2 - Date().timeIntervalSince(ultimoPedido)
        if falta > 0 { try? await Task.sleep(for: .seconds(falta)) }
        ultimoPedido = Date()
        var r = URLRequest(url: u); r.setValue(quem, forHTTPHeaderField: "User-Agent")
        guard let (d, x) = try? await Self.rede.data(for: r), let h = x as? HTTPURLResponse else { throw FalhaDaWiki.parar }
        prova("WIKIPÉDIA \(h.statusCode) \(lingua) \(titulo)")
        if h.statusCode == 404 { return nil }
        if h.statusCode != 200 { aviso("wikipédia: \(h.statusCode), fico por aqui"); throw FalhaDaWiki.parar }
        return Wiki.ler(d)
    }

    // Quantos discos e canções dos que o ZP tem aparecem na página: é a prova de que é o mesmo.
    func condiz(_ p: PaginaDaWiki, _ nome: String, _ deles: [Int]) -> Bool {
        func f(_ t: String) -> String { palavras(t.replacingOccurrences(of: "\\s*[\\(\\[].*$", with: "", options: .regularExpression)) }
        let la = " " + palavras(p.prosa.map(\.1).joined(separator: " ") + " " + p.discos.map(\.titulo).joined(separator: " | ")) + " ", eu = palavras(nome)
        let sem = eu.hasPrefix("the ") ? String(eu.dropFirst(4)) : eu
        if !(" " + palavras(p.titulo + " " + p.abertura) + " ").contains(" \(sem) ") { return false }
        let albuns = Set(deles.map { f(M[$0].album) }).filter { $0.count > 3 && $0 != eu && $0 != sem && la.contains(" \($0) ") }
        let cancoes = Set(deles.map { f(M[$0].titulo) }).filter { $0.count > 7 && $0 != eu && la.contains(" \($0) ") }
        return !albuns.isEmpty || cancoes.count > 1
    }

    // Um artista: a página dele, e a dos discos se a houver. Seis pedidos no máximo por língua.
    @discardableResult func consultarArtista(_ nome: String, _ deles: [Int]) async throws -> Bool {
        let portugues = deles.filter { ["Fado", "Portuguesa", "Brasileira"].contains(M[$0].genero) }.count * 2 > deles.count
        let limpo = nome.replacingOccurrences(of: "[‐‑]", with: "-", options: .regularExpression), eu = simples(limpo)
        for lingua in portugues ? ["pt", "en"] : ["en", "pt"] {
            var fila = [limpo], vistas = Set<String>(), pedidos = 0
            let parenteses = lingua == "pt" ? ["banda", "cantor", "cantora", "músico"] : ["band", "musician", "singer"]
            while !fila.isEmpty, pedidos < 6 {
                let t = fila.removeFirst()
                if !vistas.insert(simples(t)).inserted { continue }
                pedidos += 1
                guard var p = try await pagina(t, lingua) else { if t == limpo { fila += parenteses.map { "\(limpo) (\($0))" } }; continue }
                let musico = Wiki.eMusico(p)
                // Os discos podem estar só na página deles.
                if musico, let d = p.discografias.first(where: { simples($0).contains(eu.hasPrefix("the") ? String(eu.dropFirst(3)) : eu) }), let q = try await pagina(d, lingua), q.discos.count > p.discos.count { p.discos = q.discos }
                if musico, condiz(p, limpo, deles) { guardarDaWiki(nome, p, lingua); return true }
                prova("  \(p.titulo): \(musico ? "é de música, mas não condiz com o que ele tem" : "não é de um músico")")
                if t == limpo { fila += p.outras.filter { simples($0).contains(eu) }.prefix(4) + parenteses.map { "\(limpo) (\($0))" } } else { fila.insert(contentsOf: p.outras.filter { simples($0).contains(eu) }.prefix(3), at: 0) }
            }
        }
        memoria.faz("INSERT OR REPLACE INTO wiki (artista, nome, estado, quando) VALUES (?, ?, 'não achei', ?)", [simples(nome), nome, iso.string(from: Date())])
        return false
    }

    func guardarDaWiki(_ nome: String, _ p: PaginaDaWiki, _ lingua: String) {
        var l = ["\(p.titulo), na Wikipédia", p.endereco, "Lido em \(iso.string(from: Date()).prefix(10)). Texto dos autores da Wikipédia, com a licença CC BY-SA 4.0. Apagar este ficheiro faz com que a Joana o esqueça.", ""]
        if !p.discos.isEmpty { l.append("DISCOS"); l += p.discos.map { "\($0.ano) — \($0.titulo)" + ($0.seccao.isEmpty ? "" : " [\($0.seccao)]") }; l.append("") }
        l.append("TEXTO"); var s = "", n = 0
        for (h, t) in p.prosa { n += t.count; if n > 60000 { break }; if h != s { s = h; l += ["", "— \(h) —"] }; l.append(t) }
        try? FileManager.default.createDirectory(at: pastaDaWikipedia, withIntermediateDirectories: true)
        guard (try? (l.joined(separator: "\n") + "\n").write(to: fichaDaWiki(nome), atomically: true, encoding: .utf8)) != nil else { return }
        let a = simples(nome)
        memoria.faz("BEGIN")
        memoria.faz("INSERT OR REPLACE INTO wiki (artista, nome, estado, titulo, endereco, quando) VALUES (?, ?, 'lida', ?, ?, ?)", [a, nome, p.titulo, p.endereco, iso.string(from: Date())])
        memoria.faz("DELETE FROM wiki_discos WHERE artista = ?", [a])
        for d in p.discos { memoria.faz("INSERT INTO wiki_discos VALUES (?, ?, ?, ?, ?)", [a, palavras(d.titulo), d.titulo, d.ano, d.seccao]) }
        memoria.faz("COMMIT")
    }

    // MARK: Sozinha, de meia em meia hora

    // Só cantores, bandas e músicos da fonoteca, os mais ouvidos primeiro. As óperas e as
    // orquestras ficam de fora: o «artista» delas é um elenco. Uma página por ano, chega.
    @discardableResult func percorrerWikipedia(limite: Date, quantos: Int) async -> Int32 {
        guard Self.quemPede != nil else { print("wikipédia: falta o contacto em genio/contacto.txt"); return 3 }
        abrirWikipedia()
        var feitos: [String: (String, Date)] = [:], lidos = 0, sem = 0
        memoria.faz("SELECT artista, estado, quando FROM wiki") { feitos[texto($0, 0)] = (texto($0, 1), iso.date(from: texto($0, 2)) ?? .distantPast) }
        let por = Dictionary(grouping: M.indices.filter { !M[$0].linha.isEmpty && !["Erudite", "Opera"].contains(M[$0].genero) }) { M[$0].artista }
        let fila = por.map { ($0.key, $0.value, $0.value.reduce(0.0) { $0 + M[$1].total }) }.filter { a, m, n in
            if (m.count < 3 && n < 10) || a.contains(";") || a.contains(",") || simples(a).count < 2 || a.range(of: "^(various|vários|varios|desconhecid|unknown)", options: [.regularExpression, .caseInsensitive]) != nil { return false }
            guard let f = feitos[simples(a)] else { return true }
            return f.0 != "esquecida" && Date().timeIntervalSince(f.1) > (f.0 == "lida" ? 365 : 120) * 86400
        }.sorted { ($0.2, $1.0) > ($1.2, $0.0) }
        do { for (a, m, _) in fila.prefix(quantos) where Date() < limite { if try await consultarArtista(a, m) { lidos += 1 } else { sem += 1 } } } catch { }
        print("wikipédia: \(lidos) artistas lidos, \(sem) sem página que condiga, \(max(0, fila.count - lidos - sem)) por ver")
        return fila.isEmpty ? 3 : 0   // 3: não há ninguém por ver
    }

    // MARK: Na conversa

    static let deDiscos = "\\b(ano|anos|data|quando|discos?|álbu(m|ns)|discografia|gravou|gravaram|lançou|lançaram|sai(u|ram)|singles?|EPs?)\\b"
    // Os parágrafos, e a secção de cada um.
    func textoDaWiki(_ nome: String) -> ([String], [String]) {
        guard let t = try? String(contentsOf: fichaDaWiki(nome), encoding: .utf8), let i = t.range(of: "\nTEXTO\n") else { return ([], []) }
        var h = "", s: [String] = [], b: [String] = []
        for l in t[i.upperBound...].components(separatedBy: "\n") where !l.isEmpty {
            if l.hasPrefix("— "), l.hasSuffix(" —") { h = String(l.dropFirst(2).dropLast(2)); continue }
            for x in Self.bocados(l) { s.append(h); b.append(x) }
        }
        return (s, b)
    }
    static let meses = ["janeiro": "January", "fevereiro": "February", "março": "March", "abril": "April", "maio": "May", "junho": "June", "julho": "July", "agosto": "August", "setembro": "September", "outubro": "October", "novembro": "November", "dezembro": "December"]
    static let diaSemAno = "\\b(?:\\d{1,2} (?:\(meses.values.joined(separator: "|")))|(?:\(meses.values.joined(separator: "|"))) \\d{1,2})\\b(?!,? \\d{4})"
    // Um nome quase igual a um que está na página é esse, mal escrito: «Madragóra» é a Madragoa.
    // «Universidade» ao pé de «University» é só português.
    func nomesCertos(_ r: String, _ lido: [String]) -> String {
        if lido.isEmpty { return r }
        func longe(_ a: [Character], _ b: [Character]) -> Int {
            var l = Array(0...b.count)
            for i in a.indices { var antes = l[0]; l[0] = i + 1; for j in b.indices { let x = l[j + 1]; l[j + 1] = min(l[j + 1] + 1, l[j] + 1, antes + (a[i] == b[j] ? 0 : 1)); antes = x } }
            return l[b.count]
        }
        var la: [String: String] = [:]
        for w in lido.joined(separator: " ").split(whereSeparator: { !$0.isLetter }) where w.count > 5 && w.first!.isUppercase { la[palavras(Self.forma(String(w)))] = String(w) }
        var certo = r
        for w in Set(r.split(whereSeparator: { !$0.isLetter }).map(String.init)) where w.count > 6 && w.first!.isUppercase {
            let f = palavras(Self.forma(w))
            if la[f] != nil || lido.contains(where: { $0.contains(w) }) { continue }
            let perto = la.filter { $0.key.prefix(5) == f.prefix(5) && $0.key.last == f.last && longe(Array($0.key), Array(f)) == 1 }
            if perto.count == 1, let c = perto.first?.value { prova("NOME: \(w) → \(c)"); certo = certo.replacingOccurrences(of: "\\b\(w)\\b", with: c, options: .regularExpression) }
        }
        return certo
    }
    // Uma data composta: o dia está na página, mas o ano que ela lhe juntou, não. Emenda-se sem
    // perguntar a ninguém: com o ano que a página dá, ou sem ano.
    func datasCertas(_ r: String, _ lido: [String]) -> String {
        var certa = r
        for m in r.matches(of: #/(\d{1,2}) de (\p{L}+) de (\d{4})/#) {
            guard let en = Self.meses[String(m.2).lowercased()] else { continue }
            let d = String(m.1), a = String(m.3), dia = "\\b(?:\(d) \(en)|\(en) \(d)|\(d)(?:º)? de \(m.2))\\b"
            let com = lido.filter { $0.range(of: dia, options: [.regularExpression, .caseInsensitive]) != nil }
            if com.isEmpty || com.contains(where: { $0.range(of: dia + "(?:,| de)? \(a)", options: [.regularExpression, .caseInsensitive]) != nil || $0.contains("parece ser \(a))") }) { continue }
            let certo = com.compactMap { $0.firstMatch(of: #/parece ser (\d{4})/#).map { String($0.1) } }.first
            let nova = "\(d) de \(m.2)" + (certo.map { " de \($0)" } ?? "")
            prova("DATA: \(m.0) → \(nova)"); certa = certa.replacingOccurrences(of: String(m.0), with: nova)
        }
        return certa
    }
    static func perguntaPorDiscos(_ p: String) -> Bool {
        p.range(of: deDiscos, options: [.regularExpression, .caseInsensitive]) != nil && p.range(of: "\\b(nasc|morr|fale[cs]|form(ou|aram)|separ|acab)", options: [.regularExpression, .caseInsensitive]) == nil
    }
    // Os discos dizem-se sem modelo; o texto, aos bocados que respondam, segundo o Gemma.
    func daWikipedia(_ pergunta: String) async -> (certo: Bool, lido: [String]) {
        abrirWikipedia()
        let d = mencoes(pergunta), nomes = Array(NSOrderedSet(array: d.artistas.map(\.0) + d.musicas.compactMap { $0.first }.map { M[$0].artista })) as! [String]
        for n in nomes.prefix(1) where Self.quemPede != nil {   // se ainda não o leu, vai lá agora
            var ja = false; memoria.faz("SELECT 1 FROM wiki WHERE artista = ?", [simples(n)]) { _ in ja = true }
            if !ja { _ = try? await consultarArtista(n, M.indices.filter { M[$0].artista == n && !M[$0].linha.isEmpty }) }
        }
        var r: [String] = [], certo = false, achadosDitos: [[String]] = []
        let chaves = nomes.map { simples($0) }
        func titulo(_ a: String) -> String { var t = a; memoria.faz("SELECT titulo FROM wiki WHERE artista = ?", [a]) { t = texto($0, 0) }; return t }
        if Self.perguntaPorDiscos(pergunta) {
            let dita = " " + palavras(pergunta) + " "
            var achados: [(String, String, String, String)] = []
            memoria.faz("SELECT d.artista, d.titulo, d.ano, d.seccao, d.forma FROM wiki_discos d WHERE length(d.forma) > 3 AND instr(?, ' ' || d.forma || ' ') > 0", [dita]) { s in
                let t = texto(s, 1), a = texto(s, 0)
                guard chaves.isEmpty || chaves.contains(a), pergunta.contains("«\(t)»") || !(nomes + [a]).contains(where: { (" " + self.palavras($0) + " ").contains(" \(self.palavras(t)) ") || simples($0).contains(simples(t)) }), let g = pergunta.range(of: t, options: [.caseInsensitive, .diacriticInsensitive]), pergunta[g].first!.isUppercase else { return }
                achados.append((a, t, texto(s, 2), texto(s, 3)))
            }
            // O single com o nome do álbum só confunde, a não ser que se pergunte por ele.
            if pergunta.range(of: "\\b(single|EP)\\b", options: [.regularExpression, .caseInsensitive]) == nil {
                let grandes = achados.filter { $0.3.range(of: "single|\\bEP|video|vídeo", options: [.regularExpression, .caseInsensitive]) == nil }
                if !grandes.isEmpty { achados = grandes }
            }
            let maior = achados.map(\.1.count).max() ?? 0
            for x in achados.filter({ $0.1.count == maior }).prefix(6) { achadosDitos.append([x.0, x.1]); r.append("[Wikipédia, «\(titulo(x.0))»] O disco «\(x.1)», de \(titulo(x.0)), é de \(x.2)" + (x.3.isEmpty ? "." : " (\(x.3)).")); certo = true; lidas.append(("«\(titulo(x.0))», na Wikipédia", r.last!)) }
            if achados.isEmpty, let a = chaves.first {
                var l: [(String, String, String)] = []
                memoria.faz("SELECT titulo, ano, seccao FROM wiki_discos WHERE artista = ? ORDER BY ano", [a]) { l.append((texto($0, 0), texto($0, 1), texto($0, 2))) }
                let grandes = l.filter { $0.2.range(of: "studio|estúdio|originais|longas", options: [.regularExpression, .caseInsensitive]) != nil }
                let quais = grandes.count > 2 ? grandes : l
                if !quais.isEmpty { r.append("[Wikipédia, «\(titulo(a))»] Discos de \(titulo(a))\(grandes.count > 2 ? ", só os álbuns de estúdio" : ""): " + quais.prefix(45).map { "«\($0.0)» (\($0.1))" }.joined(separator: ", ") + (quais.count > 45 ? ", e mais \(quais.count - 45)." : ".")); lidas.append(("«\(titulo(a))», na Wikipédia", r.last!)); certo = pergunta.range(of: "\\b(discos|álbuns|discografia|singles|EPs)\\b", options: [.regularExpression, .caseInsensitive]) != nil }
            }
        }
        if certo {
            // Com o disco vem o que o artigo conta dele: o ano, sozinho, é meia resposta.
            for (a, t) in Array(NSOrderedSet(array: achadosDitos)).prefix(2).compactMap({ $0 as? [String] }).map({ ($0[0], $0[1]) }) {
                var nome = a; memoria.faz("SELECT nome FROM wiki WHERE artista = ?", [a]) { nome = texto($0, 0) }
                let b = textoDaWiki(nome).1.filter { $0.range(of: t, options: [.caseInsensitive, .diacriticInsensitive]) != nil && $0.range(of: "«\(t)»|\\b\(NSRegularExpression.escapedPattern(for: t))\\b", options: .regularExpression) != nil }
                for x in b.prefix(3) { r.append("[Wikipédia, «\(titulo(a))»] " + x) }
            }
            return (true, r)
        }
        for n in nomes.prefix(2) {
            let (seccoes, b) = textoDaWiki(n)
            if b.isEmpty { continue }
            let t = (try? String(contentsOf: fichaDaWiki(n), encoding: .utf8)) ?? ""
            let ingles = t.contains("//en.wikipedia"), fora = Set(palavras(Self.forma(n)).split(separator: " ").map(String.init))
            let extra = !ingles ? "" : await fala.responder(["Pergunta: «\(pergunta) \(seguintes)»"], "Escreve só de seis a dez palavras em inglês que devam vir no parágrafo que responde a esta pergunta, separadas por vírgulas: verbos e substantivos simples, com os sinónimos (para «separar-se»: split, disbanded, breakup, finished).", temperatura: 0, maximo: 60, aParte: true) ?? ""
            let procuro = Set(palavras(Self.forma(pergunta + " " + seguintes + " " + extra)).split(separator: " ").map { String($0.prefix(6)) }.filter { $0.count > 3 && !Self.vazias.contains($0) }).subtracting(fora.map { String($0.prefix(6)) })
            // Uma palavra que está em toda a página («band», «years») não escolhe parágrafo nenhum; uma rara, sim.
            // O título da secção conta com ele: «Break-up». (À separação dos Beatles vinham os de Hamburgo, 2027-01-02.)
            let formas = zip(b, seccoes).map { x, h in Set(palavras(Self.forma(h + " " + x)).split(separator: " ").map { String($0.prefix(6)) }) }
            let daSeccao = seccoes.map { Set(palavras(Self.forma($0)).split(separator: " ").map { String($0.prefix(6)) }) }
            var raro: [String: Double] = [:]
            for w in procuro { let n = formas.filter { $0.contains(w) }.count; if n > 0 { raro[w] = log(1 + Double(b.count) / Double(n)) } }
            // A abertura do artigo resume-o: vai sempre, sem mais exame.
            let abertura = Array(b.indices.prefix { seccoes[$0].isEmpty }.prefix(4))
            let c = b.indices.filter { !abertura.contains($0) }.map { k in (k, formas[k].reduce(0.0) { $0 + (raro[$1] ?? 0) } + daSeccao[k].reduce(0.0) { $0 + (raro[$1] ?? 0) }) }
                .filter { $0.1 > 0 }.sorted { ($0.1, $1.0) > ($1.1, $0.0) }.prefix(14)
            prova("WIKI, CANDIDATAS: " + c.map { "\($0.0)" }.joined(separator: " ") + " de \(b.count) (\(extra))")
// Escolhe o da Apple: acertou tanto como o Gemma, em seis perguntas, e leva um quarto do tempo (2027-01-02).
            var notados: [(Int, Double)] = []
            for (k, p) in c {
                let excerto = "«\(b[k].prefix(900))»\n\nPerguntas: «\(pergunta) \(seguintes)»"
                // Com as perguntas seguintes à mistura dava a mesma nota a tudo. Pergunta-se-lhe duas vezes, com a
                // pergunta só e alargada, e somam-se: à separação dos Beatles vieram os seis parágrafos certos.
                var soma: Double?
                for q in [pergunta, pergunta + " Quando, como e porquê?"] {
                    if let a = await fala.tronco("Artigo sobre \(n).\n\nPergunta: «\(q)»\n\nParágrafo: «\(b[k].prefix(900))»", "Avalias se um parágrafo ajuda a responder a uma pergunta.", Ajuda.self) { soma = (soma ?? -2) + Double(a.nota) }
                }
                if let soma { notados.append((k, soma)) }
                else { notados.append((k, fala.encefalo == nil ? p : 5 * fala.peso("Excerto de um artigo sobre \(n): " + excerto + "\n\nEste excerto ajuda a responder a alguma destas perguntas?"))) }
            }
            let bons = notados.enumerated().filter { $0.element.1 > 0 }.sorted { ($0.element.1, $1.offset) > ($1.element.1, $0.offset) }.map(\.element).prefix(6)
            prova("NOTAS: " + notados.map { "\($0.0)=\(Int($0.1))" }.joined(separator: " "))
            // A razão de uma coisa vem muitas vezes no parágrafo a seguir.
            var quais = bons.map(\.0)
            if let k = quais.first, k + 1 < b.count, !quais.contains(k + 1) { quais.append(k + 1) }
            quais = abertura + quais.sorted()   // pela ordem em que as coisas aconteceram
            // «On 20 September», sem ano: é o último de que se falou antes, na mesma secção. Sem isto,
            // a saída do Lennon passou de 1969 para 1970, o ano que estava à mão (2027-01-02).
            func anoCorrente(_ k: Int) -> String {
                if b[k].range(of: Self.diaSemAno, options: .regularExpression) == nil { return "" }
                for j in stride(from: k, through: 0, by: -1) where seccoes[j] == seccoes[k] {
                    let t = j < k ? b[j] : String(b[k][..<b[k].range(of: Self.diaSemAno, options: .regularExpression)!.lowerBound])
                    if let a = t.matches(of: #/\b((?:19|20)\d\d)\b/#).last { return " (nas datas sem ano, parece ser \(a.1))" }
                }
                return ""
            }
            for k in quais { r.append("[Wikipédia, «\(titulo(simples(n)))»\(anoCorrente(k))] " + b[k]); lidas.append(("«\(titulo(simples(n)))», na Wikipédia", b[k])) }
        }
        return (false, r)
    }

    // genio wikipedia PASTA [--artista A] [--quantos N] [--html FICHEIRO]
    func wikipedia() async -> Int32 {
        if let f = opcaoDeTexto("--html") {   // uma página já guardada: vê-se como a lê, sem ir à rede
            guard let d = try? Data(contentsOf: URL(filePath: f)), let p = Wiki.ler(d) else { return 1 }
            let a = opcaoDeTexto("--artista") ?? "", deles = M.indices.filter { M[$0].artista == a && !M[$0].linha.isEmpty }
            print("\(p.titulo) | \(p.endereco)\nmúsico: \(Wiki.eMusico(p)), condiz: \(condiz(p, a, deles)), \(p.discos.count) discos, \(p.prosa.count) parágrafos, discografia: \(p.discografias.first ?? "não há")\n\(p.abertura)")
            for x in p.discos { print("  \(x.ano) — \(x.titulo) [\(x.seccao)]") }
            return 0
        }
        abrirWikipedia()
        if let a = opcaoDeTexto("--artista") {
            let r = (try? await consultarArtista(a, M.indices.filter { M[$0].artista == a && !M[$0].linha.isEmpty })) ?? false
            print(r ? fichaDaWiki(a).path : "não encontrei página que condiga com «\(a)»"); return 0
        }
        return await percorrerWikipedia(limite: Date() + 900, quantos: opcao("--quantos", 10))
    }
}
