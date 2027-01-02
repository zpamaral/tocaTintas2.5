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
    // Das passagens que teve à frente, as que passaram para a resposta.
    func apontarFontes(_ resposta: String) {
        func raras(_ t: String) -> Set<String> { Set(palavras(Self.forma(t)).split(separator: " ").map(String.init).filter { $0.count > 5 }) }
        let dita = raras(resposta), n = lidas.map { dita.intersection(raras($0.1)).count }, melhor = n.max() ?? 0
        fontes = []
        for (k, l) in lidas.enumerated() where n[k] >= 2 && 2 * n[k] >= melhor && !fontes.contains(l.0) { fontes.append(l.0) }
        // Um artigo em inglês não partilha palavras com a resposta; se mais nada a explica, foi ele.
        if fontes.isEmpty, let w = lidas.first(where: { $0.0.hasSuffix("na Wikipédia") }) { fontes = [w.0] }
    }

    func abrirEstante() {
        memoria.faz("CREATE TABLE IF NOT EXISTS livros (ficheiro TEXT PRIMARY KEY, titulo TEXT NOT NULL, paginas INTEGER NOT NULL, lidas INTEGER NOT NULL DEFAULT 0, marca TEXT, autor TEXT, ano TEXT, tipo TEXT) WITHOUT ROWID")
        memoria.faz("CREATE VIRTUAL TABLE IF NOT EXISTS passagens USING fts5 (forma, texto UNINDEXED, livro UNINDEXED, pagina UNINDEXED, tokenize = 'unicode61 remove_diacritics 2')")
    }

    // Um texto comprido que o ZP lhe cola na conversa é leitura, e não palavra
    // dele: vai para a estante, consulta-se como os livros, e não se agarra às
    // canções de que fale. (A 2027-01-01 passava por ensino dele, espalhava-se
    // por todos os títulos que trazia e chegou a inventar uma família.)
    static let kComprido = 400
    // Nenhum entra sem o ZP o rever, e editar: até lá espera em `por_rever`.
    // Quantas passagens ficaram na estante, se foi para lá como ficheiro.
    @discardableResult func guardarLeitura(_ cru: String, _ sobre: String, titulo: String = "") -> Int? {
        if sobre.isEmpty { return porNaEstante(cru, titulo) }
        abrirEstante()
        let t = (sobre.isEmpty ? "" : "Sobre \(sobre): ") + cru
        var repetido = false
        memoria.faz("SELECT 1 FROM passagens WHERE livro LIKE 'colado:%' AND texto = ?", [Self.bocados(t).first ?? t]) { _ in repetido = true }
        if repetido { return nil }
        let f = "colado:" + UUID().uuidString
        memoria.faz("BEGIN")
        memoria.faz("INSERT INTO livros (ficheiro, titulo, paginas, lidas) VALUES (?, 'um texto que o ZP me mostrou, e que reviu', 1, 1)", [f])
        for b in Self.bocados(t) { memoria.faz("INSERT INTO passagens (forma, texto, livro, pagina) VALUES (?,?,?,1)", [Self.forma(b), b, f]) }
        memoria.faz("COMMIT")
        return nil
    }
    func deixarPorRever(_ t: String, _ sobre: String) {
        memoria.faz("INSERT INTO por_rever (texto, sobre, quando) SELECT ?, ?, ? WHERE NOT EXISTS (SELECT 1 FROM por_rever WHERE texto = ?)", [t, sobre, iso.string(from: Date()), t])
    }
    // O que é de uma canção ou de um adjectivo revê-se nas perguntas; o resto, na conversa.
    func porRever(_ janela: String) -> [String: Any] {
        let qual = "sobre \(janela == "perguntas" ? "" : "NOT ")LIKE '%«%»%'"
        var d: [String: Any] = ["porRever": 0]
        memoria.faz("SELECT COUNT(*) FROM por_rever WHERE visto = 0 AND \(qual)") { d["porRever"] = Int(sqlite3_column_int($0, 0)) }
        memoria.faz("SELECT id, texto, sobre FROM por_rever WHERE visto = 0 AND \(qual) ORDER BY quando, id LIMIT 1") { d["paraRever"] = ["id": Int(sqlite3_column_int64($0, 0)), "texto": texto($0, 1), "sobre": texto($0, 2)] }
        return d
    }
    // Um texto colado raramente traz o título da canção. É a da pergunta que ela
    // tinha feito, se o texto falar nela; senão, a da que ele respondeu há instantes.
    func aProposito(_ t: String, _ quando: Date?) -> String {
        func cancaoDe(_ p: String) -> String? { p.firstMatch(of: #/(?:O disco )?«[^»]+», (?:por|de) .+?(?=, (?:soa-me|diz ser|não tem))/#).map { String($0.0) } }
        let agora = iso.string(from: quando ?? Date()), dito = " " + palavras(t) + " "
        var pendente: String?, antes: String?
        memoria.faz("SELECT texto FROM perguntas WHERE respondida_em >= ? ORDER BY respondida_em LIMIT 1", [agora]) { pendente = texto($0, 0) }
        if quando == nil { pendente = proximaPergunta()?["texto"] as? String }
        if let c = pendente.flatMap(cancaoDe), let n = c.firstMatch(of: #/«([^»]+)»/#), palavras(String(n.1)).split(separator: " ").filter({ $0.count > 3 }).allSatisfy({ dito.contains(" \($0) ") }) { return c }
        memoria.faz("SELECT texto FROM perguntas WHERE respondida_em < ? AND strftime('%s', ?) - strftime('%s', respondida_em) <= 60 ORDER BY respondida_em DESC LIMIT 1", [agora, agora]) { antes = texto($0, 0) }
        if antes == nil, quando != nil {   // colou e respondeu logo a seguir
            memoria.faz("SELECT texto FROM perguntas WHERE respondida_em >= ? AND strftime('%s', respondida_em) - strftime('%s', ?) <= 120 ORDER BY respondida_em LIMIT 1", [agora, agora]) { antes = texto($0, 0) }
        }
        return antes.flatMap(cancaoDe) ?? ""
    }
    // Os que ficaram na memória como ensino dele, e as melodias que se ligaram por causa deles.
    func arrumarColados() {
        // Os que foram para a estante antes de haver revisão voltam atrás, à espera do visto.
        abrirEstante()
        var semVisto: [String] = []
        memoria.faz("SELECT ficheiro FROM livros WHERE ficheiro LIKE 'colado:%' AND titulo NOT LIKE '%reviu'") { semVisto.append(texto($0, 0)) }
        for f in semVisto {
            var t = "", sobre = ""
            memoria.faz("SELECT texto FROM passagens WHERE livro = ? ORDER BY rowid", [f]) { t += (t.isEmpty ? "" : "\n\n") + texto($0, 0).trimmingCharacters(in: .whitespaces) }
            if let m = t.firstMatch(of: #/^Sobre ((?:O disco )?«[^»]+», (?:por|de) [^:]+): /#) { sobre = String(m.1); t = String(t[m.range.upperBound...]) }
            memoria.faz("BEGIN")
            if !t.isEmpty { deixarPorRever(t, sobre) }
            memoria.faz("DELETE FROM passagens WHERE livro = ?", [f]); memoria.faz("DELETE FROM livros WHERE ficheiro = ?", [f])
            memoria.faz("COMMIT")
        }
        var textos: [(String, Date?)] = [], ids: [Int] = [], melodias: [Int] = []
        memoria.faz("SELECT id, objecto, quando FROM factos WHERE vale = 1 AND relacao = 'nota' AND length(objecto) > ?", [Self.kComprido]) { ids.append(Int(sqlite3_column_int64($0, 0))); let t = texto($0, 1); if !textos.contains(where: { $0.0 == t }) { textos.append((t, iso.date(from: texto($0, 2)))) } }
        if ids.isEmpty { return }
        memoria.faz("""
            SELECT m.id FROM factos m JOIN factos n ON n.sujeito = m.sujeito AND n.relacao = 'nota' AND n.vale = 1 AND length(n.objecto) > ?
            WHERE m.vale = 1 AND m.relacao = 'melodia' AND m.origem = 'zp' AND m.id > n.id AND abs(strftime('%s', m.quando) - strftime('%s', n.quando)) <= 2
              AND NOT EXISTS (SELECT 1 FROM perguntas p WHERE p.sujeito = m.sujeito AND p.relacao = 'melodia' AND p.objecto = m.objecto AND p.resposta = 'sim')
            """, [Self.kComprido]) { melodias.append(Int(sqlite3_column_int64($0, 0))) }
        for (t, q) in textos { deixarPorRever(t, aProposito(t, q)) }
        for i in ids + melodias { memoria.faz("UPDATE factos SET vale = 0 WHERE id = ?", [i]) }
        aviso("memória: \(textos.count) textos colados ficaram à espera de revisão, \(melodias.count) melodias falsas deixaram de valer")
    }

    // Continua de onde ia: um livro só de imagens leva minutos.
    @discardableResult func lerLivros(limite: Date, ate maximo: Int = .max) async -> [String] {
        abrirEstante()
        let pdfs = daEstante(["pdf"])
        var mudou = false, dito: [String] = []
        // O que se tirou da estante deixa de contar.
        var arrumados: [String] = []
        memoria.faz("SELECT ficheiro FROM livros") { arrumados.append(texto($0, 0)) }
        for f in arrumados where f.lowercased().hasSuffix(".pdf") && !pdfs.contains(where: { $0.0 == f }) {
            esquecerLivro(f); mudou = true
        }
        for (f, u) in pdfs {
            guard let d = PDFDocument(url: u), !d.isLocked else { aviso("livros: não abri \(u.lastPathComponent)"); continue }
            let t = Self.titulo(d, u)
            if d.pageCount > maximo { continue }   // os grandes ficam para o estudo
            memoria.faz("INSERT OR IGNORE INTO livros (ficheiro, titulo, paginas) VALUES (?,?,?)", [f, t, d.pageCount])
            memoria.faz("UPDATE livros SET titulo = ? WHERE ficheiro = ? AND titulo <> ?", [t, f, t])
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
            if lidas > de { mudou = true; dito.append("li \(lidas == d.pageCount ? "" : "parte de ")«\(t)», \(lidas == 1 ? "uma página" : "\(lidas) páginas")"); print(String(format: "livros: «%@», páginas %d a %d de %d, em %.0f s", t, de + 1, lidas, d.pageCount, Date().timeIntervalSince(t0))) }
        }
        if mudou || !FileManager.default.fileExists(atPath: relatoDaEstante.path) { relatar() }
        return dito
    }
    // O título e o autor que o PDF traz, sem os restos de quem o fez.
    nonisolated static func titulo(_ d: PDFDocument, _ u: URL) -> String {
        // «Autor, Título (ano)» no nome do ficheiro foi o ZP que o pôs, e ganha ao que vier lá dentro,
        // onde o «Kind of Blue» do Barrett trazia por título a palavra «title» (2027-01-02).
        let nome = u.deletingPathExtension().lastPathComponent.precomposedStringWithCanonicalMapping
        if let m = nome.wholeMatch(of: #/([^,]+), (.+) \((1[5-9]|20)\d\d\)/#) { return "\(m.1.contains(" ") ? "\(m.2), de \(m.1)" : nome)" }
        func limpo(_ a: PDFDocumentAttribute) -> String {
            ((d.documentAttributes?[a] as? String) ?? "").replacingOccurrences(of: "^Microsoft Word - |\\.docx?$|\\.rtf$", with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        }
        let t = limpo(.titleAttribute), a = limpo(.authorAttribute)
        let titulo = t.count > 3 && !["title", "untitled"].contains(t.lowercased()) ? t : u.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "[-_]", with: " ", options: .regularExpression)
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
    static let vazias: Set<String> = ["quando", "porque", "razao", "qual", "quais", "quem", "onde", "sobre", "depois", "antes", "sabes", "achas", "dizes", "disse", "foram", "eram", "tinha", "tinham", "seria", "entre", "muito", "muita", "muitos", "muitas", "outra", "outro", "outras", "outros", "esta", "este", "isso", "aquilo", "ainda", "tambem", "importancia", "gostas", "gosto", "ouvir", "ouves", "conta", "fala", "falame", "querias", "bom", "obrigado", "obrigada", "passou", "durante", "atraves"]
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
    func lidoSobre(_ frase: String, _ nomes: [String], gente: [String] = [], tambem: String = "") async -> [String] {
        abrirEstante()
        var n = 0
        memoria.faz("SELECT COUNT(*) FROM livros WHERE lidas > 0") { n = Int(sqlite3_column_int($0, 0)) }
        if n == 0 || frase.count < 12 { return [] }
        let extra = !tambem.isEmpty ? tambem : await fala.responder(["Pergunta: «\(frase)»"], "Vais procurar a resposta no índice de livros de história do fado e do jazz, em português e em inglês. Escreve só de três a oito palavras ou nomes próprios a procurar, separados por vírgulas, nas duas línguas quando forem diferentes. Se for um cumprimento, um pedido para tocar música ou conversa que nenhum livro esclareça, escreve só: nada.", temperatura: 0, maximo: 50, aParte: true) ?? ""
        // As palavras dele também contam. Só um cumprimento, ou coisa que o valha, não se procura.
        let dele = frase.split { !$0.isLetter }.map(String.init).filter { $0.count > 4 && !Self.vazias.contains(palavras($0)) }
        let conversa = palavras(extra) == "nada" || extra.isEmpty
        if conversa && nomes.isEmpty && (dele.count < 2 || !frase.contains("?")) { return [] }
        let vulgares: Set<String> = ["fado", "fados", "jas", "jazz", "musica", "music", "history", "historia", "album", "disco", "cancao", "song", "nada", "the", "and", "para", "como", "origem", "origin"]
        // Os nomes que ele disse valem mais; as palavras que estão em todo o lado, quase nada.
        var peso: [String: Double] = [:]
        func juntar(_ t: String, _ p: Double) {
            let f = palavras(Self.forma(t))
            if f.count < 3 || f.count > 50 { return }
            if f.contains(" ") { peso["\"\(f)\""] = 0.3 * p }   // as palavras dela já contam por si
            for w in f.split(separator: " ").map(String.init) where w.count > 3 && !vulgares.contains(w) { 
                let q = w.count > 6 ? "\"\(w.dropLast(2))\" *" : "\"\(w)\""   // «influenciaram» também dá com «influência»
                peso[q] = max(peso[q] ?? 0, p)
            }
        }
        for w in dele { juntar(w, 1) }
        for t in extra.components(separatedBy: CharacterSet(charactersIn: ",;\n")) { juntar(t, 1) }
        for t in nomes { juntar(t, 2) }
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
        // Um texto que ele mostrou é sobre uma canção de alguém: só serve se se falar
        // dela ou de quem a canta. O do Júlio Resende punha piano no Marceneiro.
        var assunto: [String: String] = [:]
        memoria.faz("SELECT livro, texto FROM passagens WHERE texto LIKE 'Sobre «%'") {
            if let m = texto($0, 1).firstMatch(of: #/^Sobre ((?:O disco )?«[^»]+», (?:por|de) [^:]+):/#) { assunto[texto($0, 0)] = String(m.1) }
        }
        let falado = " " + ([frase] + nomes).map { palavras(Self.forma($0)) }.joined(separator: " ") + " "
        for id in Array(nota.keys) {
            var livro = ""
            memoria.faz("SELECT livro FROM passagens WHERE rowid = ?", [id]) { livro = texto($0, 0) }
            guard let a = assunto[livro] else { continue }
            let partes = a.components(separatedBy: "», ").flatMap { $0.components(separatedBy: " & ") }.map { palavras(Self.forma($0.replacingOccurrences(of: "^(por|de|O disco) ", with: "", options: .regularExpression))) }
            // De quem não está na fonoteca, serve qualquer texto que fale dele.
            if !gente.isEmpty {
                var t = ""
                memoria.faz("SELECT texto FROM passagens WHERE rowid = ?", [id]) { t = " " + self.palavras(Self.forma(texto($0, 0))) + " " }
                if gente.contains(where: { t.contains(" \(self.palavras(Self.forma($0))) ") }) { continue }
            }
            if !partes.contains(where: { $0.count > 3 && falado.contains(" \($0) ") }) { nota[id] = nil }
        }
        // Quem escreveu um livro da estante não diz lá o próprio nome: «o que achava o Seldes
        // do jazz?» procura-se no livro dele, e aí até «jazz» e «fado» contam.
        var dele_ = Set<Int>(), livrosDele: [String] = []
        let perguntada = " " + palavras(frase) + " "
        memoria.faz("SELECT ficheiro, autor FROM livros WHERE COALESCE(autor, '') <> ''") { s in
            let a = self.palavras(texto(s, 1)), apelido = a.split(separator: " ").last.map(String.init) ?? a
            if a.contains(" "), perguntada.contains(" \(a) ") || apelido.count > 4 && perguntada.contains(" \(apelido) ") && frase.contains(apelido.prefix(1).uppercased() + apelido.dropFirst()) { livrosDele.append(texto(s, 0)) }
        }
        for livro in livrosDele {
            let doNome = Set(palavras(deQuemE(livro)).split(separator: " ").map(String.init))
            var conta: [Int: Double] = [:], procuradas = Set(peso.keys)
            // Conta-se o tamanho da palavra como ele a disse: a forma de «jazz» é «jas», e por ter três letras nunca se procurava.
            let perguntadas = Set(frase.split(whereSeparator: { !$0.isLetter }).filter { $0.count > 3 }.map { palavras(Self.forma(String($0))) }.filter { $0.count > 2 && !Self.vazias.contains($0) && !doNome.contains($0) })
            for w in perguntadas { procuradas.insert("\"\(w)\"") }
            var total = 1.0
            memoria.faz("SELECT COUNT(*) FROM passagens WHERE livro = ?", [livro]) { total = max(1, sqlite3_column_double($0, 0)) }
            for q in procuradas {
                var quais: [Int] = []
                memoria.faz("SELECT rowid FROM passagens WHERE passagens MATCH ? AND livro = ?", [q, livro]) { quais.append(Int(sqlite3_column_int64($0, 0))) }
                for id in quais { conta[id, default: 0] += (peso[q] ?? 1) * log(1 + total / Double(quais.count)) }
            }
            // O capítulo que trata do assunto repete-lhe o nome, página após página: no do Seldes, «jazz».
            var vezes: [Int: Int] = [:]
            memoria.faz("SELECT rowid, forma FROM passagens WHERE livro = ?", [livro]) { s in
                let k = texto(s, 1).split(whereSeparator: { !$0.isLetter }).filter { perguntadas.contains($0.lowercased()) }.count
                if k > 0 { vezes[Int(sqlite3_column_int64(s, 0))] = min(k, 3) }
            }
            for id in conta.keys { conta[id]! += 0.5 * Double((-4...4).reduce(0) { $0 + (vezes[id + $1] ?? 0) }) + Double(vezes[id] ?? 0) }
            for (id, v) in conta { nota[id] = 3 * v; dele_.insert(id) }   // foi por ele que se perguntou
        }
        // Perguntando-se por alguém ou por uma canção, só serve o que fale deles: pela
        // Ada de Castro vinha a Custódia Maria, só por ser de fados (2027-01-01).
        var chamados: [String] = []
        for nome in nomes {
            let n = palavras(Self.forma(nome))
            if n.count > 3 { chamados.append(n) }
            if artistasDitos[n] != nil, let apelido = n.split(separator: " ").last, artistasDitos[String(apelido)] != nil { chamados.append(String(apelido)) }
        }
        let antesDosNomes = nota
        if !chamados.isEmpty {
            for id in Array(nota.keys) where !dele_.contains(id) {
                var t = ""
                memoria.faz("SELECT p.texto || ' ' || COALESCE((SELECT q.texto FROM passagens q WHERE q.rowid = p.rowid - 1 AND q.livro = p.livro), '') FROM passagens p WHERE p.rowid = ?", [id]) { t = " " + self.palavras(Self.forma(texto($0, 0))) + " " }
                if !chamados.contains(where: { t.contains(" \($0) ") }) { nota[id] = nil }
            }
        }
        if nota.isEmpty, gente.isEmpty { nota = antesDosNomes }   // um título metido na pergunta por acaso não cala os livros
        if nota.isEmpty { return [] }
        let sozinhas = nota
        // Um livro que fala do assunto fala dele em passagens seguidas: as vizinhas apoiam-se.
        for (k, v) in nota { nota[k] = v + 0.3 * (sozinhas[k - 1] ?? 0) + 0.3 * (sozinhas[k + 1] ?? 0) }
        var donos = Set<String>()
        for m in nota.sorted(by: { ($0.value, $1.key) > ($1.value, $0.key) }).prefix(10) { memoria.faz("SELECT livro FROM passagens WHERE rowid = ?", [m.key]) { donos.insert(texto($0, 0)) } }
        for f in porIdentificar() where donos.contains(f) { await identificar(f) }
        melhorUtilidade = 0
        var r: [String] = [], tamanho = 0, usadas = Set<Int>(), desmentem = Set<Int>()
        var melhores = Array(nota.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(4))
        // Dez candidatas pelas palavras; depois ela lê-as de uma vez, e diz quais respondem.
        // (2027-01-01: só pelas palavras, tornava a dar com 14 de 34 passagens; assim, com 26, em 14 s.)
        if fala.encefalo != nil, nota.count > 1 {
            let c = nota.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(10)
            var excertos = ""
            for (k, x) in c.enumerated() { memoria.faz("SELECT texto FROM passagens WHERE rowid = ?", [x.key]) { excertos += "[\(k + 1)] \(texto($0, 0).prefix(600))\n\n" } }
            // E diz de que espécie é cada uma: de um sumário tirou «um caso bicudo» por descrição,
            // e do que o Queriol cita para o negar, que o conde andava com boleeiros (2027-01-01).
            let dito = await fala.responder([excertos + "Pergunta: «\(frase.prefix(400))»"], """
                Recebes excertos numerados de livros e uma pergunta. Para cada excerto escreve uma linha: número = ESPÉCIE, utilidade.
                ESPÉCIE: SUMÁRIO (lista de títulos, de assuntos ou de páginas, que não conta nada), RELATO (conta ou explica), DESMENTE (cita uma coisa para a negar) ou VERSOS.
                utilidade: de 0 (não responde à pergunta) a 3 (responde-lhe em cheio).
                """, temperatura: 0, maximo: 130, aParte: true) ?? ""
            var util: [Int: Int] = [:], sumarios = Set<Int>()
            for l in dito.components(separatedBy: "\n") {
                // umas vezes escreve «1 = RELATO, 2», outras «[1] RELATO = 2»
                guard let m = l.firstMatch(of: #/(\d+)\W+([\p{L}]{5,})\W+(\d)/#), let k = Int(m.1), k >= 1, k <= c.count else { continue }
                if m.2.hasPrefix("SUM") { sumarios.insert(k - 1); continue }
                if m.2.hasPrefix("DESM") { desmentem.insert(c[k - 1].key) }
                util[k - 1] = Int(m.3)
            }
            melhorUtilidade = util.values.max() ?? 0
            prova("PASSAGENS: " + dito.replacingOccurrences(of: "\n", with: "; "))
            if !util.isEmpty || !sumarios.isEmpty, melhorUtilidade == 0 { return [] }   // nada disto responde: à frente dela, só a confundia
            let ordem = util.filter { $0.value > 0 }.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map(\.key)
            if ordem.isEmpty && conversa && nomes.isEmpty { return [] }
            // As que ela apontou, pela ordem dela; se não se percebeu o que disse, as das palavras.
            let resto = ordem.isEmpty ? Array(c.indices.prefix(4)) : []
            melhores = (ordem.prefix(4) + resto).enumerated().map { (key: c[$0.element].key, value: 1 - 0.1 * Double($0.offset)) }
        }
        if melhores.isEmpty { return [] }   // só havia sumários
        for (k, m) in melhores.enumerated() where m.value > 0.45 * melhores.first!.value {
            for id in k == 0 ? [m.key, m.key + 1] : [m.key] where tamanho < 2600 && usadas.insert(id).inserted {   // da melhor, também o que vem a seguir
                memoria.faz("SELECT p.texto, l.titulo, CASE WHEN p.livro LIKE 'colado:%' THEN 0 ELSE p.pagina END, p.livro = (SELECT livro FROM passagens WHERE rowid = ?), p.livro FROM passagens p JOIN livros l ON l.ficheiro = p.livro WHERE p.rowid = ?", [m.key, id]) { s in
                    if sqlite3_column_int(s, 3) == 0 { return }
                    let deQue = assunto[texto(s, 4)].map { texto(s, 0).hasPrefix("Sobre ") ? "" : "Sobre \($0): " } ?? ""
                    let dono = self.deQuemE(texto(s, 4))
                    r.append((dono.isEmpty ? "" : "[\(dono.replacingOccurrences(of: ", (?=\\d)", with: ", num livro de ", options: .regularExpression))] ") + (desmentem.contains(id) ? "(cita isto para o negar) " : "") + deQue + texto(s, 0)); tamanho += r.last!.count
                    let pagina = sqlite3_column_int(s, 2), f = texto(s, 1) + (pagina > 0 ? ", p. \(pagina)" : "")
                    self.lidas.append((f, deQue + texto(s, 0)))
                    aviso("  \(f): \(r.last!.prefix(90))")
                }
            }
        }
        return r
    }
}
