//
//  corpus.swift
//
//  O que o ZP lhe ensina por atacado. Um texto de qualquer tamanho é um ficheiro
//  na estante (genio/livros), com ou sem pastas: lê-se por inteiro, sem deixar
//  nada de fora, relê-se quando muda e esquece-se quando de lá sai. Um texto
//  comprido colado na conversa, que não seja sobre uma canção, vira um destes
//  ficheiros. O que entrou e o que ficou de fora diz-se sempre, em «O que a Joana leu».
//

import AppKit
import PDFKit
import SQLite3

let relatoDaEstante = pastaDosLivros.appending(path: "— O que a Joana leu.txt")

extension Cerebro {
    static let deTexto: Set<String> = ["txt", "md", "text", "rtf", "rtfd", "doc", "docx", "odt"]   // html não: o macOS ia à rede buscar as imagens

    func daEstante(_ quais: Set<String>) -> [(String, URL)] {
        let raiz = pastaDosLivros.resolvingSymlinksInPath()
        var r: [(String, URL)] = []
        guard let e = FileManager.default.enumerator(at: raiz, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        for case let u as URL in e where quais.contains(u.pathExtension.lowercased()) && u.lastPathComponent != relatoDaEstante.lastPathComponent {
            r.append((String(u.resolvingSymlinksInPath().path.dropFirst(raiz.path.count + 1)).precomposedStringWithCanonicalMapping, u))
        }
        return r.sorted { $0.0 < $1.0 }
    }
    func marca(_ u: URL) -> String {
        let a = try? FileManager.default.attributesOfItem(atPath: u.path)
        return "\((a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)|\(a?[.size] as? Int ?? 0)|2"   // o 2 é da maneira de ler: mudando ela, relê-se tudo
    }
    func colunaDaMarca() {
        var ha = Set<String>()
        memoria.faz("SELECT name FROM pragma_table_info('livros')") { ha.insert(texto($0, 0)) }
        for c in ["marca", "autor", "ano", "tipo"] where !ha.contains(c) { memoria.faz("ALTER TABLE livros ADD COLUMN \(c) TEXT") }
    }
    func esquecerLivro(_ f: String) { memoria.faz("DELETE FROM passagens WHERE livro = ?", [f]); memoria.faz("DELETE FROM livros WHERE ficheiro = ?", [f]) }

    // Aos bocados, por frases inteiras e sem deitar nada fora: uma lista de datas é tão precisa como a prosa.
    static func bocadosDeTexto(_ s: String) -> [String] {
        var r: [String] = [], b = ""
        func fecha() { let x = b.trimmingCharacters(in: .whitespacesAndNewlines); if !x.isEmpty { r.append(x) }; b = "" }
        for p in s.replacingOccurrences(of: "\r\n?", with: "\n", options: .regularExpression).components(separatedBy: "\n") {
            let q = p.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
            if q.isEmpty { if b.count > 350 { fecha() }; continue }
            if b.count + q.count > 700, b.count > 200 { fecha() }
            if q.count <= 900 { b += (b.isEmpty ? "" : "\n") + q; continue }
            q.enumerateSubstrings(in: q.startIndex..., options: .bySentences) { f, _, _, _ in
                guard var f else { return }
                if b.count + f.count > 700, b.count > 200 { fecha() }
                while f.count > 1400 { b += f.prefix(1000); fecha(); f = String(f.dropFirst(1000)) }
                b += f
            }
            b += "\n"
        }
        fecha()
        // Um resto de duas linhas não se entende sozinho.
        if r.count > 1, r.last!.count < 120 { let u = r.removeLast(); r[r.count - 1] += "\n" + u }
        return r
    }

    // No cimo do ficheiro podem vir «Título:», «Autor:» e «Sobre:», uma por linha.
    func lerFicheiro(_ f: String, _ u: URL) -> Int {
        var t: String?
        if ["txt", "md", "text"].contains(u.pathExtension.lowercased()) {
            t = (try? String(contentsOf: u, encoding: .utf8)) ?? (try? String(contentsOf: u, encoding: .utf16)) ?? (try? String(contentsOf: u, encoding: .windowsCP1252))
        } else { t = (try? NSAttributedString(url: u, options: [:], documentAttributes: nil))?.string }
        guard var t, t.contains(where: { $0.isLetter }) else { aviso("estante: não percebi \(f)"); return 0 }
        var titulo = u.deletingPathExtension().lastPathComponent, autor = "", sobre = "", ano = ""
        // Dos livros do Project Gutenberg, só o livro: o rosto diz quem o escreveu, e a licença não interessa a ninguém.
        if let de = t.range(of: "\\*\\*\\* ?START OF (THE|THIS) PROJECT GUTENBERG[^\\n]*\\n", options: .regularExpression) {
            let rosto = String(t[..<de.lowerBound])
            func campo(_ c: String) -> String { rosto.range(of: "(?m)^\(c): *[^\\r\\n]+", options: .regularExpression).map { rosto[$0].dropFirst(c.count + 1).trimmingCharacters(in: .whitespaces) } ?? "" }
            if !campo("Title").isEmpty { titulo = campo("Title") }
            autor = campo("Author")
            ano = campo("Original publication").firstMatch(of: #/\b(1[5-9]\d\d|20\d\d)\b/#).map { String($0.1) } ?? ""   // «Release date» é a do ficheiro
            t = String(t[de.upperBound...])
            if let ate = t.range(of: "\\*\\*\\* ?END OF (THE|THIS) PROJECT GUTENBERG", options: .regularExpression) { t = String(t[..<ate.lowerBound]) }
        }
        var linhas = t.components(separatedBy: .newlines)
        while let l = linhas.first {
            if let m = l.firstMatch(of: #/^\s*(Título|Autora?|Sobre|Ano)\s*:\s*(.+?)\s*$/#) {
                if m.1 == "Título" { titulo = String(m.2) } else if m.1 == "Sobre" { sobre = String(m.2) } else if m.1 == "Ano" { ano = String(m.2) } else { autor = String(m.2) }
            } else if !l.trimmingCharacters(in: .whitespaces).isEmpty { break }
            linhas.removeFirst()
        }
        let bs = Self.bocadosDeTexto(linhas.joined(separator: "\n"))
        if bs.isEmpty { return 0 }
        memoria.faz("BEGIN")
        esquecerLivro(f)
        memoria.faz("INSERT INTO livros (ficheiro, titulo, paginas, lidas, marca, autor, ano) VALUES (?,?,1,1,?,NULLIF(?, ''),NULLIF(?, ''))", [f, titulo + (autor.isEmpty ? "" : ", de \(autor)"), marca(u), autor, ano])
        for (k, b) in bs.enumerated() {
            // De quem ou de que se fala: à cabeça, para uma canção; em cada passagem que o não diga, para o resto.
            let x = sobre.isEmpty || (sobre.hasPrefix("«") ? k > 0 : (" " + palavras(b) + " ").contains(" " + palavras(sobre) + " ")) ? b : (sobre.hasPrefix("«") ? "Sobre " : "") + sobre + ": " + b
            memoria.faz("INSERT INTO passagens (forma, texto, livro, pagina) VALUES (?,?,?,0)", [Self.forma(x), x, f])
        }
        memoria.faz("COMMIT")
        return bs.count
    }

    // Os ficheiros de texto novos ou mudados. Diz o que leu, para o ZP o saber.
    @discardableResult func lerTextos() -> [String] {
        abrirEstante(); colunaDaMarca()
        let ha = daEstante(Self.deTexto)
        var marcas: [String: String] = [:], dito: [String] = [], mudou = false
        memoria.faz("SELECT ficheiro, COALESCE(marca, '') FROM livros WHERE ficheiro NOT LIKE 'colado:%'") { marcas[texto($0, 0)] = texto($0, 1) }
        for f in marcas.keys where Self.deTexto.contains((f as NSString).pathExtension.lowercased()) && !ha.contains(where: { $0.0 == f }) { esquecerLivro(f); mudou = true }
        for (f, u) in ha where marcas[f] != marca(u) {
            let n = lerFicheiro(f, u), nome = u.deletingPathExtension().lastPathComponent
            dito.append(n == 0 ? "não percebi «\(nome)»" : "li «\(nome)» por inteiro, em \(n) \(n == 1 ? "passagem" : "passagens")"); mudou = true
        }
        if mudou { relatar() }
        return dito
    }

    // O que ele pôs na estante desde há pouco, para a conversa: os textos todos e os PDF curtos.
    func novidadesDaEstante() async -> String {
        let novas = lerTextos() + (await lerLivros(limite: Date() + 8, ate: 60))
        return novas.isEmpty ? "" : enumerar(novas).prefix(1).uppercased() + enumerar(novas).dropFirst() + "."
    }

    // Um texto que não é sobre uma canção fica à vista na estante, onde se emenda e de onde se tira.
    func porNaEstante(_ t: String, _ titulo_: String) -> Int {
        abrirEstante(); colunaDaMarca()
        let primeira = t.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
        var nome = !titulo_.isEmpty ? titulo_ : primeira.count <= 80 ? primeira : primeira.split(separator: " ").prefix(8).joined(separator: " ") + "…"
        nome = nome.replacingOccurrences(of: "/", with: "∕").replacingOccurrences(of: ":", with: " —").trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        if nome.isEmpty { nome = "Texto" }
        let pasta = pastaDosLivros.appending(path: "Textos")
        try? FileManager.default.createDirectory(at: pasta, withIntermediateDirectories: true)
        var u = pasta.appending(path: nome + ".txt"), k = 2
        while let velho = try? String(contentsOf: u, encoding: .utf8) {
            if velho == t { break }   // o mesmo, mostrado outra vez
            u = pasta.appending(path: "\(nome) \(k).txt"); k += 1
        }
        guard (try? t.write(to: u, atomically: true, encoding: .utf8)) != nil else { return 0 }
        let n = lerFicheiro("Textos/" + u.lastPathComponent.precomposedStringWithCanonicalMapping, u)
        relatar()
        return n
    }
    // A canção da pergunta à vista só é o assunto se o texto falar dela. (A História
    // do Fado ficou presa a «O Marceneiro», e o Bocage passou a letrista, 2027-01-01.)
    func assuntoCerto(_ t: String, _ sobre: String) -> String {
        guard let m = sobre.firstMatch(of: #/«([^»]+)», (?:por|de) (.+)$/#) else { return t.count > Self.kComprido ? "" : sobre }
        let titulo = palavras(semParenteses(String(m.1))), cabeca = " " + palavras(String(t.prefix(600))) + " ", tudo = " " + palavras(t) + " "
        if titulo.isEmpty { return sobre }
        if t.count > 2500 { return t.contains("«\(m.1)»") || cabeca.contains(" \(titulo) ") ? sobre : "" }
        return t.count <= Self.kComprido || tudo.contains(" \(titulo) ") || tudo.contains(" \(palavras(String(m.2))) ") ? sobre : ""
    }

    // Quem escreveu, quando, e que espécie de texto é: lê-se no rosto, uma vez. O modelo
    // procura, mas só fica o que estiver lá escrito; o ano que os outros livros lhe derem
    // vale mais do que o lido numa digitalização (o de 1903 lia-se «1908», 2027-01-01).
    func identificar(_ f: String) async {
        var titulo = "", autor: String?, ano: String?, tipo: String?, ha = false
        memoria.faz("SELECT titulo, autor, ano, tipo FROM livros WHERE ficheiro = ?", [f]) { s in
            func v(_ i: Int32) -> String? { sqlite3_column_type(s, i) == SQLITE_NULL ? nil : texto(s, i) }
            ha = true; titulo = texto(s, 0); autor = v(1); ano = v(2); tipo = v(3)
        }
        guard ha, tipo == nil, fala.encefalo != nil else { return }
        var rosto = ""
        memoria.faz("SELECT texto FROM passagens WHERE livro = ? AND texto NOT LIKE '%Google%' ORDER BY rowid LIMIT 10", [f]) { if rosto.count < 3600 { rosto += texto($0, 0) + "\n" } }
        memoria.faz("SELECT texto FROM passagens WHERE livro = ? ORDER BY rowid DESC LIMIT 1", [f]) { rosto += "[…]\n" + texto($0, 0).suffix(500) }
        let tudo = (f as NSString).deletingPathExtension + "\n" + titulo + "\n" + rosto
        let r = await fala.responder(["Ficheiro: \(f)\nTítulo: \(titulo)\n\nPrimeiras páginas, e o fim:\n\(rosto)"], """
            Identifica este texto. Escreve só três linhas:
            AUTOR: quem ESCREVEU este texto, só o nome. Numa recensão é quem a assina, e não o autor do livro de que ela fala. Se não se souber: nada
            ANO: o ano em que este texto foi publicado pela primeira vez, se lá estiver escrito; não serve o de um livro citado nem o de um livro recenseado. Se não se souber: nada
            TIPO: em poucas palavras e em português: livro, tese, artigo, notas, ou «recensão de» e a obra
            """, temperatura: 0, maximo: 90, aParte: true) ?? ""
        if r.isEmpty { return }
        func linha(_ k: String) -> String {
            let x = r.components(separatedBy: "\n").first { $0.hasPrefix(k + ":") }?.dropFirst(k.count + 1).trimmingCharacters(in: CharacterSet(charactersIn: " .«»")) ?? ""
            return palavras(x) == "nada" ? "" : x
        }
        let la = " " + palavras(tudo) + " "
        if autor == nil { let a = linha("AUTOR"); autor = !a.isEmpty && a.count < 60 && palavras(a).split(separator: " ").allSatisfy({ la.contains(" \($0) ") }) ? a : "" }
        if ano == nil {
            let a = linha("ANO"); ano = a.wholeMatch(of: #/1[5-9]\d\d|20\d\d/#) != nil && tudo.contains(a) ? a : ""
            if let m = (f as NSString).deletingPathExtension.firstMatch(of: #/\((1[5-9]\d\d|20\d\d)\)/#) { ano = String(m.1) }   // o ZP pô-lo no nome
            else if let n = autor, n.contains(" ") {
                var votos: [String: Int] = [:]
                memoria.faz("SELECT texto FROM passagens WHERE livro <> ? AND passagens MATCH ?", [f, "\"\(palavras(Self.forma(n)))\""]) {
                    for m in texto($0, 0).matches(of: #/\p{L},? \((1[5-9]\d\d|20\d\d)/#) where texto($0, 0)[..<m.range.upperBound].dropLast(5).trimmingCharacters(in: CharacterSet(charactersIn: " ,(")).hasSuffix(n) { votos[String(m.1), default: 0] += 1 }
                }
                if let v = votos.max(by: { ($0.value, $1.key) < ($1.value, $0.key) }) { ano = v.key }
            }
        }
        memoria.faz("UPDATE livros SET autor = ?, ano = ?, tipo = ? WHERE ficheiro = ?", [autor ?? "", ano ?? "", String(linha("TIPO").prefix(90)), f])
    }
    func porIdentificar() -> [String] {
        var l: [String] = []
        memoria.faz("SELECT ficheiro FROM livros WHERE tipo IS NULL AND lidas > 0 AND ficheiro NOT LIKE 'colado:%'") { l.append(texto($0, 0)) }
        return l
    }
    // «Alberto Pimentel, 1904», para pôr à frente de cada passagem; vazio nos textos colados.
    func deQuemE(_ f: String) -> String {
        var q = ""
        memoria.faz("SELECT COALESCE(autor, ''), COALESCE(ano, ''), COALESCE(tipo, '') FROM livros WHERE ficheiro = ? AND ficheiro NOT LIKE 'colado:%'", [f]) { s in
            let a = texto(s, 0), n = texto(s, 1), t = texto(s, 2)
            q = a.isEmpty && n.isEmpty ? "autor e ano desconhecidos" : (a.isEmpty ? "autor desconhecido" : a) + ", " + (n.isEmpty ? "sem data" : n)
            if t.lowercased().hasPrefix("recens") { q += ", numa \(t.prefix(1).lowercased() + t.dropFirst())" }
        }
        return q
    }

    // O que há na estante, e quanto de cada livro lá ficou.
    func relatar() {
        var l = ["O que a Joana leu, \(Date().formatted(date: .abbreviated, time: .shortened)). Este ficheiro é ela que o escreve.", ""]
        memoria.faz("SELECT l.ficheiro, l.titulo, l.paginas, l.lidas, COUNT(p.rowid), l.tipo FROM livros l LEFT JOIN passagens p ON p.livro = l.ficheiro WHERE l.ficheiro NOT LIKE 'colado:%' GROUP BY l.ficheiro ORDER BY l.ficheiro") { s in
            let f = texto(s, 0), pdf = f.lowercased().hasSuffix(".pdf"), n = sqlite3_column_int(s, 2), lidas = sqlite3_column_int(s, 3)
            l.append("\(f)\n    «\(texto(s, 1))»: \(sqlite3_column_int(s, 4)) passagens, " + (pdf ? lidas < n ? "\(lidas) de \(n) páginas lidas; o resto lê-se no estudo" : "\(n) páginas; índices, notas soltas e páginas ilegíveis ficaram de fora" : "o texto todo") + (sqlite3_column_type(s, 5) == SQLITE_NULL ? "" : "\n    De: \(self.deQuemE(f))"))
        }
        memoria.faz("SELECT COUNT(*) FROM livros WHERE ficheiro LIKE 'colado:%'") { l.append("\nE \(sqlite3_column_int($0, 0)) textos sobre canções, mostrados na conversa.") }
        l.append("\nSe o autor ou o ano estiverem errados: num texto, escreve no cimo «Autor:» e «Ano:»; num PDF, põe o ano no nome, entre parênteses.")
        try? (l.joined(separator: "\n") + "\n").write(to: relatoDaEstante, atomically: true, encoding: .utf8)
    }

    // Serve para alguma coisa? Tira-se uma pergunta de passagens ao acaso, e vê-se se
    // a procura, só com a pergunta, volta a dar com elas.
    // Com --perguntas FICHEIRO, guarda-as da primeira vez e repete-as das outras.
    func provarEstante(_ quantas: Int, _ so: String, _ ficheiro: String?) async -> Int32 {
        struct Prova: Codable { var p: String, t: String, livro: String }
        abrirEstante()
        var provas = ficheiro.flatMap { lerJSON(URL(filePath: $0), [Prova].self) } ?? []
        if provas.isEmpty {
            var ids: [(String, String)] = []
            memoria.faz("SELECT texto, livro FROM passagens WHERE livro LIKE ? AND length(texto) > 250 ORDER BY random() LIMIT ?", ["%" + so + "%", quantas]) { ids.append((texto($0, 0), texto($0, 1))) }
            for (t, livro) in ids {
                let p = await fala.responder(["Excerto: «\(t)»"], "Escreve, em português, uma pergunta curta que uma pessoa curiosa faria e a que este excerto responde. Nomeia a pessoa, o lugar ou a coisa de que ele fala, para se perceber sozinha. Não digas «excerto» nem «texto». Se o excerto for ilegível ou não disser nada, escreve só: nada.", temperatura: 0.2, maximo: 60, aParte: true) ?? ""
                if palavras(p) != "nada", p.count >= 12 { provas.append(Prova(p: p, t: t, livro: livro)) }
            }
            if let ficheiro { escreverJSON(provas, URL(filePath: ficheiro)) }
        }
        var certas = 0
        let t0 = Date()
        for x in provas {
            let d = mencoes(x.p), g = gente(x.p, d), r = await lidoSobre(x.p, g.isEmpty ? d.musicas.map { semParenteses(M[$0[0]].titulo) } + d.artistas.map(\.0) : g, gente: g)
            let bem = r.contains { $0.hasSuffix(x.t) }
            certas += bem ? 1 : 0
            print("\(bem ? "✓" : "✗")  \(x.livro.prefix(16)): \(x.p)" + (bem ? "" : "\n      queria: \(x.t.prefix(150))\n      deu: \(r.first.map { String($0.prefix(150)) } ?? "nada")"))
            fflush(stdout)
        }
        print(String(format: "%d de %d, %.0f s cada", certas, provas.count, Date().timeIntervalSince(t0) / Double(max(provas.count, 1)))); return 0
    }
}
