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
        return "\((a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)|\(a?[.size] as? Int ?? 0)"
    }
    func colunaDaMarca() {
        var ha = false
        memoria.faz("SELECT 1 FROM pragma_table_info('livros') WHERE name = 'marca'") { _ in ha = true }
        if !ha { memoria.faz("ALTER TABLE livros ADD COLUMN marca TEXT") }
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
        guard let t, t.contains(where: { $0.isLetter }) else { aviso("estante: não percebi \(f)"); return 0 }
        var titulo = u.deletingPathExtension().lastPathComponent, autor = "", sobre = "", linhas = t.components(separatedBy: .newlines)
        while let l = linhas.first {
            if let m = l.firstMatch(of: #/^\s*(Título|Autora?|Sobre)\s*:\s*(.+?)\s*$/#) {
                if m.1 == "Título" { titulo = String(m.2) } else if m.1 == "Sobre" { sobre = String(m.2) } else { autor = String(m.2) }
            } else if !l.trimmingCharacters(in: .whitespaces).isEmpty { break }
            linhas.removeFirst()
        }
        let bs = Self.bocadosDeTexto(linhas.joined(separator: "\n"))
        if bs.isEmpty { return 0 }
        memoria.faz("BEGIN")
        esquecerLivro(f)
        memoria.faz("INSERT INTO livros (ficheiro, titulo, paginas, lidas, marca) VALUES (?,?,1,1,?)", [f, titulo + (autor.isEmpty ? "" : ", de \(autor)"), marca(u)])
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

    // O que há na estante, e quanto de cada livro lá ficou.
    func relatar() {
        var l = ["O que a Joana leu, \(Date().formatted(date: .abbreviated, time: .shortened)). Este ficheiro é ela que o escreve.", ""]
        memoria.faz("SELECT l.ficheiro, l.titulo, l.paginas, l.lidas, COUNT(p.rowid) FROM livros l LEFT JOIN passagens p ON p.livro = l.ficheiro WHERE l.ficheiro NOT LIKE 'colado:%' GROUP BY l.ficheiro ORDER BY l.ficheiro") { s in
            let f = texto(s, 0), pdf = f.lowercased().hasSuffix(".pdf"), n = sqlite3_column_int(s, 2), lidas = sqlite3_column_int(s, 3)
            l.append("\(f)\n    «\(texto(s, 1))»: \(sqlite3_column_int(s, 4)) passagens, " + (pdf ? lidas < n ? "\(lidas) de \(n) páginas lidas; o resto lê-se no estudo" : "\(n) páginas; índices, notas soltas e páginas ilegíveis ficaram de fora" : "o texto todo"))
        }
        memoria.faz("SELECT COUNT(*) FROM livros WHERE ficheiro LIKE 'colado:%'") { l.append("\nE \(sqlite3_column_int($0, 0)) textos sobre canções, mostrados na conversa.") }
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
