// Os livros da Joana: os PDF que estiverem em genio/livros, na pasta de dados da
// aplicação. Lêem-se uma vez, página a página (os que só têm imagens, com o
// reconhecimento de texto do macOS), e ficam aos bocados na memória dela, com
// índice. Na conversa vai lá buscar o que vier a propósito, e diz-o por palavras
// suas; de que livro é, só se lho perguntarem.

import Foundation
import PDFKit
import SQLite3
import Vision

let pastaDosLivros = minha.appending(path: "livros")

extension Cerebro {
    func abrirEstante() {
        memoria.faz("CREATE TABLE IF NOT EXISTS livros (ficheiro TEXT PRIMARY KEY, titulo TEXT NOT NULL, paginas INTEGER NOT NULL, lidas INTEGER NOT NULL DEFAULT 0) WITHOUT ROWID")
        memoria.faz("CREATE VIRTUAL TABLE IF NOT EXISTS passagens USING fts5 (forma, texto UNINDEXED, livro UNINDEXED, pagina UNINDEXED, tokenize = 'unicode61 remove_diacritics 2')")
    }

    // Continua de onde ia: um livro só de imagens leva minutos.
    func lerLivros(limite: Date) async {
        abrirEstante()
        let pdfs = ((try? FileManager.default.contentsOfDirectory(at: pastaDosLivros, includingPropertiesForKeys: nil)) ?? []).filter { $0.pathExtension.lowercased() == "pdf" }.sorted { $0.path < $1.path }
        // O que se tirou da estante deixa de contar.
        var arrumados: [String] = []
        memoria.faz("SELECT ficheiro FROM livros") { arrumados.append(texto($0, 0)) }
        for f in arrumados where !pdfs.contains(where: { $0.lastPathComponent == f }) {
            memoria.faz("DELETE FROM passagens WHERE livro = ?", [f]); memoria.faz("DELETE FROM livros WHERE ficheiro = ?", [f])
        }
        for u in pdfs {
            guard let d = PDFDocument(url: u), !d.isLocked else { aviso("livros: não abri \(u.lastPathComponent)"); continue }
            let f = u.lastPathComponent, t = Self.titulo(d, u)
            memoria.faz("INSERT OR IGNORE INTO livros (ficheiro, titulo, paginas) VALUES (?,?,?)", [f, t, d.pageCount])
            var lidas = 0
            memoria.faz("SELECT lidas FROM livros WHERE ficheiro = ?", [f]) { lidas = Int(sqlite3_column_int($0, 0)) }
            let t0 = Date(), de = lidas
            while lidas < d.pageCount, Date() < limite {
                // Oito de cada vez; cada grupo fica guardado por inteiro ou não fica.
                let ate = min(lidas + 8, d.pageCount)
                var paginas: [Int: String] = [:]
                await withTaskGroup(of: (Int, String).self) { g in
                    for p in lidas..<ate {
                        guard let pagina = d.page(at: p) else { continue }
                        let escrito = pagina.string ?? ""
                        if escrito.count > 120 { paginas[p] = escrito; continue }
                        guard let imagem = Self.imagem(pagina) else { continue }
                        g.addTask { (p, await Self.reconhecer(imagem)) }
                    }
                    for await (p, s) in g { paginas[p] = s }
                }
                memoria.faz("BEGIN")
                for (p, s) in paginas.sorted(by: { $0.key < $1.key }) {
                    for b in Self.bocados(s) { memoria.faz("INSERT INTO passagens (forma, texto, livro, pagina) VALUES (?,?,?,?)", [Self.forma(b), b, f, p + 1]) }
                }
                memoria.faz("UPDATE livros SET lidas = ? WHERE ficheiro = ?", [ate, f])
                memoria.faz("COMMIT")
                lidas = ate
            }
            if lidas > de { print(String(format: "livros: «%@», páginas %d a %d de %d, em %.0f s", t, de + 1, lidas, d.pageCount, Date().timeIntervalSince(t0))) }
        }
    }
    // O título e o autor que o PDF traz, sem os restos de quem o fez.
    nonisolated static func titulo(_ d: PDFDocument, _ u: URL) -> String {
        func limpo(_ a: PDFDocumentAttribute) -> String {
            ((d.documentAttributes?[a] as? String) ?? "").replacingOccurrences(of: "^Microsoft Word - |\\.docx?$|\\.rtf$", with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        }
        let t = limpo(.titleAttribute), a = limpo(.authorAttribute)
        let titulo = t.count > 3 ? t : u.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "[-_]", with: " ", options: .regularExpression)
        return titulo + (a.contains(" ") ? ", de \(a)" : "")
    }
    nonisolated static func imagem(_ p: PDFPage) -> CGImage? {
        let r = p.bounds(for: .cropBox), e = 2400 / max(r.height, 1)
        return p.thumbnail(of: CGSize(width: r.width * e, height: r.height * e), for: .cropBox).cgImage(forProposedRect: nil, context: nil, hints: nil)
    }
    nonisolated static func reconhecer(_ i: CGImage) async -> String {
        var r = RecognizeTextRequest()
        r.recognitionLevel = .accurate; r.usesLanguageCorrection = true
        r.recognitionLanguages = [Locale.Language(identifier: "pt-PT"), Locale.Language(identifier: "pt-BR"), Locale.Language(identifier: "en-US")]
        return ((try? await r.perform(on: i)) ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }
    // Frases inteiras, até perto de 700 letras; índices, notas soltas e números de página ficam de fora.
    nonisolated static func bocados(_ s: String) -> [String] {
        let t = s.replacingOccurrences(of: "[-¬]\\s*\\n\\s*(?=\\p{Ll})", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        var r: [String] = [], b = ""
        t.enumerateSubstrings(in: t.startIndex..., options: .bySentences) { f, _, _, _ in
            guard let f else { return }
            if b.count + f.count > 700, b.count > 200 { r.append(b); b = "" }
            b += f
        }
        if !b.isEmpty { r.append(b) }
        var curtos: [String] = []
        for x in r {
            if x.count <= 1400 { curtos.append(x); continue }
            for de in stride(from: 0, to: x.count, by: 1000) { curtos.append(String(x.dropFirst(de).prefix(1000))) }
        }
        return curtos.filter { (x: String) -> Bool in
            let letras = x.filter { $0.isLetter }.count
            return x.count > 80 && letras * 10 > x.count * 7 && !x.contains(". . .") && !x.contains(".....")
        }
    }

    // A graphya arrevezada de 1903, a de antes do acordo e a de depois, todas
    // reduzidas à mesma forma: «theatro», «portuguez», «damno», «sahir», «scena»,
    // «acto» e «ato». Só serve para procurar; aplica-se ao livro e à pergunta.
    nonisolated static func forma(_ t: String) -> String {
        var s = t.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil).replacingOccurrences(of: "ç", with: "ss")
            .folding(options: [.diacriticInsensitive], locale: nil)
        for (a, b) in [("ph", "f"), ("th", "t"), ("rh", "r"), ("ch(?=[rl])", "c"), ("y", "i"), ("z", "s"), ("mn", "n"), ("gn(?=[aeiou]l)", "n"),
                       ("\\bsc(?=[ei])", "c"), ("(?<=[aeiou])[cp](?=[ts])", ""), ("(?<=[aeiou])h(?=[aeiou])", ""), ("([a-z])\\1+", "$1")] {
            s = s.replacingOccurrences(of: a, with: b, options: .regularExpression)
        }
        return s
    }

    // As passagens que respondem: as palavras da frase e as que a Joana lhe
    // juntar, em português e em inglês, porque os livros estão nas duas línguas.
    func lidoSobre(_ frase: String, _ nomes: [String]) async -> [String] {
        abrirEstante()
        var n = 0
        memoria.faz("SELECT COUNT(*) FROM livros WHERE lidas > 0") { n = Int(sqlite3_column_int($0, 0)) }
        if n == 0 || frase.count < 12 { return [] }
        let extra = await fala.responder(["Pergunta: «\(frase)»"], "Vais procurar a resposta no índice de livros de história do fado e do jazz, em português e em inglês. Escreve só de três a oito palavras ou nomes próprios a procurar, separados por vírgulas, nas duas línguas quando forem diferentes. Se for um cumprimento, um pedido para tocar música ou conversa que nenhum livro esclareça, escreve só: nada.", temperatura: 0, maximo: 50, aParte: true) ?? ""
        if palavras(extra) == "nada" || extra.isEmpty { return [] }
        let vulgares: Set<String> = ["fado", "fados", "jas", "jazz", "musica", "music", "history", "historia", "album", "disco", "cancao", "song", "nada", "the", "and", "para", "como", "origem", "origin"]
        // Os nomes que ele disse valem mais; as palavras que estão em todo o lado, quase nada.
        var peso: [String: Double] = [:]
        func juntar(_ t: String, _ p: Double) {
            let f = palavras(Self.forma(t))
            if f.count < 3 || f.count > 50 { return }
            if f.contains(" ") { peso["\"\(f)\""] = 0.3 * p }   // as palavras dela já contam por si
            for w in f.split(separator: " ").map(String.init) where w.count > 3 && !vulgares.contains(w) { peso["\"\(w)\""] = max(peso["\"\(w)\""] ?? 0, p) }
        }
        for t in extra.components(separatedBy: CharacterSet(charactersIn: ",;\n")) { juntar(t, 1) }
        for t in nomes { juntar(t, 1) }
        for (k, w) in frase.split(whereSeparator: { !$0.isLetter }).enumerated() where k > 0 && w.first!.isUppercase { juntar(String(w), 2) }
        var total = 1.0
        memoria.faz("SELECT COUNT(*) FROM passagens") { total = max(1, sqlite3_column_double($0, 0)) }
        var nota: [Int: Double] = [:]
        for (q, p) in peso {
            var quais: [Int] = []
            memoria.faz("SELECT rowid FROM passagens WHERE passagens MATCH ?", [q]) { quais.append(Int(sqlite3_column_int64($0, 0))) }
            if quais.isEmpty { continue }
            for r in quais { nota[r, default: 0] += p * log(total / Double(quais.count)) }
        }
        let sozinhas = nota
        // Um livro que fala do assunto fala dele em passagens seguidas: as vizinhas apoiam-se.
        for (k, v) in nota { nota[k] = v + 0.3 * (sozinhas[k - 1] ?? 0) + 0.3 * (sozinhas[k + 1] ?? 0) }
        fontes = []
        var r: [String] = [], tamanho = 0, usadas = Set<Int>()
        let melhores = nota.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(4)
        for (k, m) in melhores.enumerated() where m.value > 0.45 * melhores.first!.value {
            for id in k == 0 ? [m.key, m.key + 1] : [m.key] where tamanho < 2600 && usadas.insert(id).inserted {   // da melhor, também o que vem a seguir
                memoria.faz("SELECT p.texto, l.titulo, p.pagina, p.livro = (SELECT livro FROM passagens WHERE rowid = ?) FROM passagens p JOIN livros l ON l.ficheiro = p.livro WHERE p.rowid = ?", [m.key, id]) { s in
                    if sqlite3_column_int(s, 3) == 0 { return }
                    r.append(texto(s, 0)); tamanho += r.last!.count
                    let f = "\(texto(s, 1)), p. \(sqlite3_column_int(s, 2))"
                    if !self.fontes.contains(f) { self.fontes.append(f) }
                    aviso("  \(f): \(r.last!.prefix(90))")
                }
            }
        }
        return r
    }
}
