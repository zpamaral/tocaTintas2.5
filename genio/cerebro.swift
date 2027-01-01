// O cérebro da Joana. Tronco: o modelo da Apple, quando não há outro. Tálamo:
// as regras que escolhem o que procurar para cada fala (`Cerebro.reunir`).
// Um hemisfério mede (ZPOuvido e as medidas); o outro tem impressões do que leu
// quando o treinaram (ZPEncefalo). O corpo caloso compara os dois: congruência,
// de −1 (contrários) a +1 (de acordo), e apoio, que é quantas provas
// independentes há. Nenhum dos dois prevalece sobre o que o ZP disser.

import Accelerate
import Foundation
import AppKit
import FoundationModels
import SQLite3

// MARK: - A memória

// Os factos, com a origem de cada um. O que o ZP disse («zp») vale mais do que
// um nome escrito num ficheiro («nome»), que vale mais do que o ouvido
// («ouvido»). Nada se apaga: o que deixa de valer fica com vale = 0.
@MainActor final class Memoria {
    private var db: OpaquePointer?
    static let forca = ["ouvido": 1, "nome": 2, "zp": 3]
    init?(_ caminho: String) {
        guard sqlite3_open(caminho, &db) == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(db, 20000)
        sqlite3_exec(db, """
            PRAGMA journal_mode = WAL;
            CREATE TABLE IF NOT EXISTS factos (id INTEGER PRIMARY KEY, sujeito TEXT NOT NULL, relacao TEXT NOT NULL, objecto TEXT NOT NULL,
                origem TEXT NOT NULL, congruencia REAL, apoio REAL, quando TEXT NOT NULL, vale INTEGER NOT NULL DEFAULT 1);
            CREATE INDEX IF NOT EXISTS factos_s ON factos (sujeito, relacao);
            CREATE TABLE IF NOT EXISTS perguntas (id INTEGER PRIMARY KEY, chave TEXT UNIQUE NOT NULL, texto TEXT NOT NULL, sujeito TEXT NOT NULL,
                relacao TEXT NOT NULL, objecto TEXT NOT NULL, peso REAL NOT NULL, congruencia REAL, apoio REAL, feita_em TEXT NOT NULL, resposta TEXT, respondida_em TEXT);
            CREATE TABLE IF NOT EXISTS melodias (a TEXT NOT NULL, b TEXT NOT NULL, inteira REAL NOT NULL, estrofes REAL NOT NULL, PRIMARY KEY (a, b)) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS soa (musica TEXT NOT NULL, estilo TEXT NOT NULL, lugar REAL NOT NULL, PRIMARY KEY (musica, estilo)) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS por_rever (id INTEGER PRIMARY KEY, texto TEXT NOT NULL, sobre TEXT NOT NULL, quando TEXT NOT NULL, visto INTEGER NOT NULL DEFAULT 0);
            CREATE TABLE IF NOT EXISTS treino (id INTEGER PRIMARY KEY, sistema TEXT NOT NULL, pedido TEXT NOT NULL, fala TEXT NOT NULL, resposta TEXT NOT NULL,
                boa INTEGER, preferida TEXT, quando TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS conversa (id INTEGER PRIMARY KEY, quem TEXT NOT NULL, texto TEXT NOT NULL, quando TEXT NOT NULL);
            """, nil, nil, nil)
    }
    deinit { sqlite3_close(db) }
    @discardableResult func faz(_ sql: String, _ v: [Any?] = [], _ cada: ((OpaquePointer) -> Void)? = nil) -> Bool {
        var s: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK, let s else { aviso("memória: \(String(cString: sqlite3_errmsg(db)))"); return false }
        defer { sqlite3_finalize(s) }
        let copia = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (k, x) in v.enumerated() {
            switch x {
            case let t as String: sqlite3_bind_text(s, Int32(k + 1), t, -1, copia)
            case let d as Double: sqlite3_bind_double(s, Int32(k + 1), d)
            case let i as Int: sqlite3_bind_int64(s, Int32(k + 1), Int64(i))
            default: sqlite3_bind_null(s, Int32(k + 1))
            }
        }
        var r = sqlite3_step(s)
        while r == SQLITE_ROW { cada?(s); r = sqlite3_step(s) }
        if r != SQLITE_DONE { aviso("memória: \(String(cString: sqlite3_errmsg(db)))") }
        return r == SQLITE_DONE
    }
    struct Facto { let sujeito: String, relacao: String, objecto: String, origem: String }
    func factos(_ onde: String = "1", _ v: [Any?] = []) -> [Facto] {
        var r: [Facto] = []
        faz("SELECT sujeito, relacao, objecto, origem FROM factos WHERE vale = 1 AND (\(onde)) ORDER BY id", v) { r.append(Facto(sujeito: texto($0, 0), relacao: texto($0, 1), objecto: texto($0, 2), origem: texto($0, 3))) }
        return r
    }
    // Uma melodia ou um estilo só tem um valor; as notas juntam-se.
    func guardar(_ sujeito: String, _ relacao: String, _ objecto: String, _ origem: String, congruencia: Double? = nil, apoio: Double? = nil) {
        let ha = factos("sujeito = ? AND relacao = ?", [sujeito, relacao])
        if ha.contains(where: { $0.objecto == objecto && Self.forca[$0.origem]! >= Self.forca[origem]! }) { return }
        if relacao == "melodia" || relacao == "estilo" {
            if ha.contains(where: { Self.forca[$0.origem]! > Self.forca[origem]! }) { return }
            faz("UPDATE factos SET vale = 0 WHERE sujeito = ? AND relacao = ?", [sujeito, relacao])
        }
        // Se ele disser que uma canção de uma família é de outra, as duas famílias são a mesma; fica o nome tradicional.
        if origem == "zp", relacao == "melodia", let velho = ha.first?.objecto, velho != objecto, velho.hasPrefix("«") || objecto.hasPrefix("«") {
            let (sai, fica) = velho.hasPrefix("«") ? (velho, objecto) : (objecto, velho)
            faz("UPDATE factos SET objecto = ? WHERE vale = 1 AND relacao = 'melodia' AND objecto = ?", [fica, sai])
            faz("INSERT INTO factos (sujeito, relacao, objecto, origem, quando) VALUES (?,?,?,?,?)", [sujeito, relacao, fica, origem, iso.string(from: Date())]); return
        }
        if origem == "zp", relacao == "melodia" { faz("UPDATE factos SET vale = 0 WHERE sujeito = ? AND relacao = 'não melodia' AND objecto = ?", [sujeito, objecto]) }
        faz("INSERT INTO factos (sujeito, relacao, objecto, origem, congruencia, apoio, quando) VALUES (?,?,?,?,?,?,?)", [sujeito, relacao, objecto, origem, congruencia, apoio, iso.string(from: Date())])
    }
}

// A canção, e não o ficheiro: a mesma em todas as edições de quem a canta.
func cancao(_ i: Int) -> String { simples(M[i].artista) + "|" + chaveDoTitulo(M[i].titulo) }
func semParenteses(_ t: String) -> String { t.replacingOccurrences(of: "\\s*[\\(\\[].*$", with: "", options: .regularExpression) }
func porQuem(_ i: Int) -> String { M[i].artista.replacingOccurrences(of: ", ", with: " / ") }

// MARK: - Quem fala

// O encéfalo, se houver modelo em Modelos/; senão, o modelo da Apple.
@MainActor final class Falante {
    private let pesado: Bool
    init(pesado: Bool = true) { self.pesado = pesado }
    lazy var encefalo: ZPEncefalo? = {   // são 7 GB: só se abre se for preciso
        let pastaDosModelos = dados.appending(path: "Modelos")
        let ha = ((try? FileManager.default.contentsOfDirectory(atPath: pastaDosModelos.path)) ?? []).filter { $0.hasSuffix(".gguf") }.sorted()
        let qual = ha.first { $0.lowercased().hasPrefix("gemma-4") } ?? ha.first
        return pesado ? qual.flatMap { ZPEncefalo(modelo: pastaDosModelos.appending(path: $0).path, contexto: 8192) } : nil
    }()
    // A área da fala: o AMALIA, treinado em português europeu. O encéfalo pensa;
    // ele diz-lhe as ideias à sua maneira, mais curtas e mais vivas. Como revisor
    // não servia: devolvia a frase igual (2027-01-01). Sem ele, fala o encéfalo.
    lazy var lingua: ZPEncefalo? = {
        let pastaDosModelos = dados.appending(path: "Modelos")
        let qual = ((try? FileManager.default.contentsOfDirectory(atPath: pastaDosModelos.path)) ?? []).filter { $0.hasSuffix(".gguf") && $0.lowercased().hasPrefix("amalia") }.sorted().first
        return pesado && encefalo != nil ? qual.flatMap { ZPEncefalo(modelo: pastaDosModelos.appending(path: $0).path, contexto: 4096) } : nil
    }()
    // Recebe o mesmo dossiê do encéfalo, inteiro: notas, leituras e o que se disse antes.
    func articular(_ ideia: String, frase: String, notas: [String], lido: [String], antes: [String], sem: String = "") -> String {
        guard ideia.count > 40, let l = lingua else { return ideia }
        let sistema = """
            És a Joana, portuguesa de Lisboa, apaixonada por fado e jazz, a conversar com o ZP, teu amigo. Tratas sempre o ZP por tu. Falas com naturalidade e com educação: frases curtas e directas, com opinião, e com os termos do ofício, sem calão nem desleixo. \
            De uma música que serve muitas letras diz-se que tem uma estrutura melódica estabelecida, que é a de tal fado, ou uma variante de um fado mais antigo; da que foi feita para um só poema, que é uma composição própria. \
            Não arrumes os fados em «tradicionais» e «puros»: o género não é fixo, e «puro», para o ZP, é quem é fiel ao idioma. Falas \
            sem linguagem de crítico nem de professora, sem elogios ao ZP e sem perguntas no fim. Recebes o que ele disse, o que sabes e o que pensas. Responde-lhe em duas ou três frases, só com isso: \
            não acrescentes nomes, datas nem factos, e não digas que te lembras de ter ouvido. Quem canta não é quem escreveu: não troques intérpretes, compositores e letristas, e se ele pedir nomes dá-os todos. \
            No que sabes, o que vem entre parênteses rectos é quem escreveu e em que ano: não o copies, e não dês a um o que é de outro. \
            Não lhe atribuas opiniões que ele não deu, nem lhe dês razão sem responderes ao que perguntou. Se o que pensas é uma dúvida, di-la como dúvida.
            """
        var sabe = (notas + lido).joined(separator: "\n- ")
        sabe = sabe.isEmpty ? "Não tens notas sobre isto." : "\n- " + String(sabe.prefix(8000))
        let conversa = antes.suffix(2).map { String($0.prefix(500)) }
        let pedido = (conversa.count == 2 ? "Antes, o ZP disse: «\(conversa[0])» e tu respondeste: «\(conversa[1])»\n" : "") + "O ZP disse: «\(frase.prefix(1200))»\nO que sabes: \(sabe)\nO que pensas: \(ideia)\n" + (sem.isEmpty ? "" : "Não digas isto, que se diria de qualquer fadista: «\(sem)» Diz só o que é particular a este caso, mesmo que seja pouco.\n") + "\nA tua resposta ao ZP:"
        let t0 = Date()
        guard var n = l.responder(a: [pedido], sistema: sistema, temperatura: 0, semente: 1, maximo: 160, bocado: nil)?.trimmingCharacters(in: .whitespacesAndNewlines) else { return ideia }
        if n.hasPrefix("«"), n.hasSuffix("»"), n.filter({ $0 == "«" }).count == 1 { n = String(n.dropFirst().dropLast()) }
        let porque = Self.aMais(n, em: frase + " " + ideia)   // lê tudo, mas os nomes são os que o encéfalo escolheu
            ?? (sim("Uma pessoa pensou: «\(ideia)» E disse: «\(n)» O que disse contradiz o que pensou?") ? "contradiz" : nil)
        if getenv("ZP_PROVA") != nil { aviso(String(format: "falar: %.1f s", Date().timeIntervalSince(t0))); aviso("PENSOU: \(ideia)\nDISSE:  \(n)\(porque.map { "\n        recusada: " + $0 } ?? "")\n") }
        return porque == nil ? n : ideia
    }
    // O que apareceu de novo ao falar, e que ninguém lhe disse; nil se nada.
    static func aMais(_ dito: String, em sabido: String) -> String? {
        if dito.count < 12 { return "vazia" }
        let la = simples(sabido)
        // Os nomes são as maiúsculas que não abrem frase.
        for r in ["(?<![.!?…:]\\s)(?<!^)(?<!«)\\b\\p{Lu}[\\p{L}’'-]+(?: (?:d[aeo]s? )?\\p{Lu}[\\p{L}’'-]+)*", "\\d+", "«[^»]+»"] {
            for m in try! NSRegularExpression(pattern: r).matches(in: dito, range: NSRange(dito.startIndex..., in: dito)) {
                let x = String(dito[Range(m.range, in: dito)!])
                // «Fado das Iscas de Álvaro Pereira» junta dois nomes sabidos; «João de Deus» é um, e novo.
                let partes = x.replacingOccurrences(of: " d[aeo]s? ", with: "|", options: .regularExpression).components(separatedBy: "|")
                if partes.contains(where: { $0.contains(" ") }), partes.allSatisfy({ la.contains(simples($0)) }) { continue }
                if !la.contains(simples(x)) && simples(x) != "zp" { return "«\(x)» é novo" }
            }
        }
        // Um passado que ela não tem.
        if dito.range(of: "\\b(lembro-me|recordo-me|lembra-me de (ter|quando)|quando (eu )?(ouvi|vi|era)|ainda me lembro)\\b", options: [.regularExpression, .caseInsensitive]) != nil { return "finge memórias" }
        return nil
    }
    var ha: Bool { encefalo != nil || SystemLanguageModel.default.isAvailable }
    func responder(_ falas: [String], _ sistema: String, temperatura: Float = 0.4, maximo: Int32 = 260, aParte: Bool = false) async -> String? {
        if let e = encefalo { e.aParte = aParte; return e.responder(a: falas, sistema: sistema, temperatura: temperatura, semente: UInt32.random(in: 1...999_999), maximo: maximo, bocado: nil) }
        guard SystemLanguageModel.default.isAvailable else { return nil }
        let antes = falas.dropLast().enumerated().map { ($0.offset % 2 == 0 ? "Ele: " : "Tu: ") + $0.element }.joined(separator: "\n")
        return try? await LanguageModelSession(instructions: sistema).respond(to: (antes.isEmpty ? "" : "A conversa até aqui:\n\(antes)\n\n") + "Ele: " + falas.last!).content
    }
    // −1 a +1, perguntado pelos dois lados; nil sem encéfalo.
    func impressao(_ afirmacao: String) -> Double? {
        guard let e = encefalo else { return nil }
        let s = "És um especialista em música. Responde apenas com «Sim» ou «Não»."
        let a = e.impressao(de: "É verdade o seguinte? " + afirmacao, sistema: s), b = e.impressao(de: "É falso o seguinte? " + afirmacao, sistema: s)
        return a.isFinite && b.isFinite ? (a - b) / 2 : nil
    }
    func sim(_ pergunta: String) -> Bool {
        guard let e = encefalo else { return false }
        let v = e.impressao(de: pergunta, sistema: "Responde apenas com «Sim» ou «Não».")
        return v.isFinite && v > 0
    }
}

// MARK: - O corpo caloso

// `medido` e `lido` vão de −1 a +1. O apoio cresce com o número de provas e com
// a firmeza de cada uma: uma certeza só, e fraca, pouco vale.
func corpoCaloso(medido: [Double], lido: Double?) -> (congruencia: Double?, apoio: Double) {
    let m = medido.isEmpty ? 0 : medido.reduce(0, +) / Double(medido.count)
    let firmes = medido.map(abs).reduce(0, +) + 0.5 * abs(lido ?? 0)   // o que se leu vale metade do que se mediu
    return (lido.map { 1 - abs(m - $0) }, 1 - exp(-firmes))
}

// MARK: - O estudo

// O que não tem melodia fixa: cada fadista estila por cima do acompanhamento.
let semMelodiaFixa: Set<String> = ["menor", "corrido", "mouraria", "menormaior", "maiormenor", "alexandrino"]
let conhecidos: Set<String> = ["modesto", "vitoria", "cravo", "alfacinha", "bailado", "tamanquinhas", "tango", "lopes", "corrido", "menor", "mouraria"]

// O nome da música tradicional, entre parênteses no ficheiro ou no título.
func nomeTradicional(_ i: Int) -> String? {
    let ficheiro = URL(filePath: M[i].linha).deletingPathExtension().lastPathComponent
    for t in [ficheiro, M[i].titulo].map(\.precomposedStringWithCanonicalMapping) {
        if let r = t.range(of: "[\\(\\[]\\s*(fado |alexandrino )[^\\)\\]]{2,40}[\\)\\]]", options: [.regularExpression, .caseInsensitive]) {
            var n = t[r].trimmingCharacters(in: CharacterSet(charactersIn: "()[] "))
            if n.range(of: "^fado (d[aeo]s? |ao |and |in |of |e |canção|triste)", options: [.regularExpression, .caseInsensitive]) != nil { continue }
            n = n.replacingOccurrences(of: "^fado ", with: "", options: [.regularExpression, .caseInsensitive])
            return n.prefix(1).uppercased() + n.dropFirst()
        }
    }
    let t = semParenteses(M[i].titulo)
    if t.lowercased().hasPrefix("fado "), conhecidos.contains(simples(String(t.dropFirst(5)))) { let n = t.dropFirst(5); return n.prefix(1).uppercased() + n.dropFirst() }
    return nil
}

// O português do ZP: o de Portugal, com a ortografia de antes do acordo.
// O modelo às vezes cola o artigo ou o «e» à palavra: «transformando asina em som»
// (2027-01-01). Só se separa o que o dicionário não conhece junto e conhece separado.
func descolar(_ t: String) -> String {
    func conhece(_ w: String) -> Bool { NSSpellChecker.shared.checkSpelling(of: w, startingAt: 0, language: "pt_PT", wrap: false, inSpellDocumentWithTag: 0, wordCount: nil).length == 0 }
    var r = t
    for m in try! NSRegularExpression(pattern: "(?<![\\p{L}’'-])(as|os|a|o|e)(\\p{Ll}{3,})(?![\\p{L}’'-])").matches(in: t, range: NSRange(t.startIndex..., in: t)).reversed() {
        guard let tudo = Range(m.range, in: t), let a = Range(m.range(at: 1), in: t), let b = Range(m.range(at: 2), in: t) else { continue }
        if !conhece(String(t[tudo])), conhece(String(t[b])) { r.replaceSubrange(tudo, with: t[a] + " " + t[b]) }
    }
    return r
}
func noPortuguesDoZP(_ t: String) -> String {
    var r = t.replacingOccurrences(of: "*", with: "").replacingOccurrences(of: "!", with: ".").replacingOccurrences(of: " - ", with: " — ").replacingOccurrences(of: "...", with: "…")
    for (a, b) in [("dezesseis", "dezasseis"), ("dezessete", "dezassete"), ("dezenove", "dezanove"), ("[Dd]izeste", "disseste"), ("registro", "registo"), ("([Bb])olieir", "$1oleeir"), ("([Ee])xêntric", "$1xcêntric"), ("\\b([Ee])xat", "$1xact"), ("\\b([Aa])tua(l|is|lmente)\\b", "$1ctua$2"),
                   ("\\b([Pp])roje(t[oa])", "$1rojec$2"), ("([Ss])ele(ç|t)", "$1elec$2"), ("([Dd])ire(ç[ãõ]|t[oa])", "$1irec$2"), ("([Pp])erspetiv", "$1erspectiv"), ("\\b([Aa])(ção|ções)\\b", "$1c$2"), ("([Cc])ole(ç|t[oai])", "$1olec$2"),
                   ("([Aa])spet", "$1spect"), ("([Aa])feto", "$1fecto"), ("\\b([Ff])ator(es)?\\b", "$1actor$2"), ("([Aa])rquitet", "$1rquitect"), ("\\b([Óó])timo", "$1ptimo"), ("elé(tric)", "eléc$1"), ("eletr", "electr"), ("([Cc])oleti", "$1olecti"), ("([Oo])bje(t[oai])", "$1bjec$2"), ("([Ss])ubjetiv", "$1ubjectiv"), ("([Ee])spetad", "$1spectad"), ("([Ee])spetácul", "$1spectácul"), ("([Rr])eflet", "$1eflect"), ("([Aa])fetiv", "$1fectiv")] {
        r = r.replacingOccurrences(of: a, with: b, options: .regularExpression)
    }
    // Só as aspas do ZP.
    r = r.replacingOccurrences(of: "[\"“]([^\"“”]+)[\"”]", with: "«$1»", options: .regularExpression)
    return descolar(r).trimmingCharacters(in: .whitespacesAndNewlines)
}

@MainActor final class Cerebro {
    let memoria: Memoria, fala: Falante
    init?(pesado: Bool = true) {
        try? FileManager.default.createDirectory(at: minha, withIntermediateDirectories: true)
        guard let m = Memoria(minha.appending(path: "memoria.sqlite").path) else { return nil }
        memoria = m; fala = Falante(pesado: pesado)
        arrumarColados()
    }
    lazy var letras: [String: Letra] = lerLetras()
    // A canção de que se está a falar: «e que outras versões há?» não a nomeia.
    var fio = ""
    func porFio(_ sujeito: String) { if let i = daCancao[sujeito]?.first { fio = "«\(semParenteses(M[i].titulo))», por \(porQuem(i))" } }
    var lidas: [(String, String)] = []
    // O que se pediu ao modelo para a última resposta: com a nota que o ZP lhe der, é
    // um exemplo para um treino futuro dos modelos. Fica só neste Mac.
    var paraTreino: (sistema: String, pedido: String)?
    func guardarExemplo(_ fala: String, _ r: inout [String: Any]) {
        guard let p = paraTreino, r["falhou"] == nil, let f = r["fim"] as? String else { return }
        memoria.faz("INSERT INTO treino (sistema, pedido, fala, resposta, quando) VALUES (?,?,?,?,?)", [p.sistema, p.pedido, fala, f, iso.string(from: Date())])
        var n = 0
        memoria.faz("SELECT MAX(id) FROM treino") { n = Int(sqlite3_column_int64($0, 0)) }
        r["treino"] = n
    }
    // «Boa», ou a maneira como ele o diria. Essa passa a ser a que ela relê na conversa.
    func avaliar(_ id: Int, _ preferida: String?, _ antes: inout [String]) {
        var era = ""
        memoria.faz("SELECT resposta FROM treino WHERE id = ?", [id]) { era = texto($0, 0) }
        guard !era.isEmpty else { return }
        guard let n = preferida?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty, n != era else { memoria.faz("UPDATE treino SET boa = 1 WHERE id = ?", [id]); return }
        memoria.faz("UPDATE treino SET boa = 0, preferida = ? WHERE id = ?", [n, id])
        memoria.faz("UPDATE conversa SET texto = ? WHERE id = (SELECT MAX(id) FROM conversa WHERE quem = 'joana' AND texto = ?)", [n, era])
        if let k = antes.lastIndex(of: era) { antes[k] = n }
    }
    var semModelos = false   // a janela das perguntas: responde-se a quase todas sem abrir os modelos
    var fontes: [String] = []   // de onde veio o que se leu para a última resposta
    lazy var daCancao: [String: [Int]] = Dictionary(grouping: M.indices.filter { !M[$0].linha.isEmpty }, by: cancao)
    func melodiaDe(_ i: Int) -> String? { memoria.factos("sujeito = ? AND relacao = 'melodia'", [cancao(i)]).first?.objecto }
    func familia(_ nome: String) -> [Int] {
        memoria.factos("relacao = 'melodia' AND objecto = ?", [nome]).flatMap { daCancao[$0.sujeito] ?? [] }
    }
    func perguntar(_ chave: String, _ t: String, _ sujeito: String, _ relacao: String, _ objecto: String, peso: Double, _ c: (congruencia: Double?, apoio: Double)) {
        memoria.faz("INSERT OR IGNORE INTO perguntas (chave, texto, sujeito, relacao, objecto, peso, congruencia, apoio, feita_em) VALUES (?,?,?,?,?,?,?,?,?)",
                    [chave, t, sujeito, relacao, objecto, peso, c.congruencia, c.apoio, iso.string(from: Date())])
    }

    // Os fados que já ouviu por inteiro: os ficheiros com esse género, e as
    // faixas do Música ouvidas enquanto tocavam. Nessas, a etiqueta da Apple não
    // chega (metade da Fernanda Maria é «Worldwide»): conta também quem canta,
    // se pelo menos um terço do que cá tem é fado.
    func fados() -> [Int] {
        var conta: [String: (fado: Int, todas: Int)] = [:]
        for i in M.indices where !M[i].linha.isEmpty {
            conta[simples(M[i].artista), default: (0, 0)].todas += 1
            if M[i].genero == "Fado" { conta[simples(M[i].artista)]!.fado += 1 }
        }
        return M.indices.filter { i in
            if M[i].linha.isEmpty { return false }
            if !M[i].linha.hasPrefix("musica:") { return M[i].genero == "Fado" }
            guard ouvidasDoMusica[i] != nil else { return false }
            let c = conta[simples(M[i].artista)]!
            return M[i].genero == "Fado" || c.fado >= 2 && c.fado * 3 >= c.todas
        }
    }

    // 1. Os nomes que já estão escritos.
    func lerNomes() -> Int {
        if getenv("ZP_PROVA") != nil { aviso("ouvidas: " + ouvidasDoMusica.keys.map { "\(M[$0].artista) — \(M[$0].titulo)" }.sorted().joined(separator: "; ") + "\nentram no estudo: \(fados().filter { ouvidasDoMusica[$0] != nil }.count)") }
        var n = 0
        for i in fados() {
            if let nome = nomeTradicional(i) { memoria.guardar(cancao(i), "melodia", nome, "nome"); n += 1 }
        }
        return n
    }

    // 2. As outras letras de cada melodia. Devolve, para cada fado, a nota
    // contra cada família: quantos desvios acima do que é costume.
    func ouvirMelodias(limite: Date) -> [(fado: Int, familia: String, irma: Int, z: Double, resto: Double)] {
        let fados = fados()
        lerImpressoes(Set(fados))
        let servem = fados.filter { (cromas[$0]?.count ?? 0) >= 240 }
        var notas: [Int: [Float]] = [:]
        for i in servem {
            let c = cromas[i]!; var p = [Float](repeating: 0, count: c.count)
            ZPMelodiaPreparar(c, Int32(c.count / 12), &p); notas[i] = p
        }
        var familias: [String: [Int]] = [:]
        for i in servem { if let n = melodiaDe(i), !semMelodiaFixa.contains(simples(n)) { familias[n, default: []].append(i) } }
        var r: [(Int, String, Int, Double, Double)] = []
        let fecho = NSLock()
        for (nome, membros) in familias.sorted(by: { $0.key < $1.key }) {
            var melhor: [Int: (Double, Int)] = [:]
            for a in membros {
                var tem: [String: (Float, Float)] = [:]
                memoria.faz("SELECT b, inteira, estrofes FROM melodias WHERE a = ?", [M[a].id]) { tem[texto($0, 0)] = (Float(sqlite3_column_double($0, 1)), Float(sqlite3_column_double($0, 2))) }
                let faltam = servem.filter { $0 != a && tem[M[$0].id] == nil }
                if !faltam.isEmpty {
                    if Date() > limite { continue }
                    var novas: [(String, Float, Float)] = []
                    let x = notas[a]!
                    DispatchQueue.concurrentPerform(iterations: faltam.count) { k in
                        let y = notas[faltam[k]]!
                        let v = ZPMelodiaInteira(x, Int32(x.count / 12), y, Int32(y.count / 12)), w = ZPMelodiaPorEstrofes(x, Int32(x.count / 12), y, Int32(y.count / 12), 24)
                        fecho.lock(); novas.append((M[faltam[k]].id, v, w)); fecho.unlock()
                    }
                    memoria.faz("BEGIN")
                    for (b, v, w) in novas { tem[b] = (v, w); memoria.faz("INSERT OR REPLACE INTO melodias VALUES (?,?,?,?)", [M[a].id, b, Double(v), Double(w)]) }
                    memoria.faz("COMMIT")
                }
                let outros = servem.filter { $0 != a && tem[M[$0].id] != nil }
                func normal(_ v: [Float]) -> [Double] {
                    let m = Double(v.sorted()[v.count / 2]), d = (v.reduce(0) { $0 + pow(Double($1) - m, 2) } / Double(v.count)).squareRoot()
                    return v.map { (Double($0) - m) / max(d, 1e-6) }
                }
                guard outros.count > 50 else { continue }
                let p = normal(outros.map { tem[M[$0].id]!.0 }), q = normal(outros.map { tem[M[$0].id]!.1 })
                for (k, b) in outros.enumerated() { let z = (p[k] + q[k]) / 2; if z > melhor[b]?.0 ?? -9 { melhor[b] = (z, a) } }
            }
            // O degrau: quanto fica acima do primeiro que não é da família nem da mesma canção.
            let fora = melhor.filter { !membros.contains($0.key) }.sorted { $0.value.0 > $1.value.0 }
            for (b, v) in melhor {
                let resto = fora.first { cancao($0.key) != cancao(b) }?.value.0 ?? 0
                r.append((b, nome, v.1, v.0, resto))
            }
        }
        return r.map { (fado: $0.0, familia: $0.1, irma: $0.2, z: $0.3, resto: $0.4) }
    }

    // 3. O que soa a quê, contra o que está escrito.
    func ouvirEstilos() -> [String: [Int: Double]] {
        let c = M.indices.filter { M[$0].vec != nil && !M[$0].linha.isEmpty }
        let v = c.flatMap { M[$0].vec! }
        let partes = c.map { i -> Int32 in Int32(simples(M[i].artista.components(separatedBy: CharacterSet(charactersIn: ",;&")).first!).utf8.reduce(5381) { ($0 &* 33 &+ Int($1)) & 0xffffff } % 5) }
        var r: [String: [Int: Double]] = [:]
        for estilo in ["Fado", "Jazz"] {
            // O que o ZP disse vale mais do que a etiqueta: é com isso que ela afina o ouvido.
            var dito: [String: Bool] = [:]
            let nome = estilo.lowercased()
            for f in memoria.factos("relacao = 'estilo' AND origem = 'zp'") {
                if f.objecto.hasPrefix("não é \(nome)") || f.objecto.hasPrefix("tem pouco de \(nome)") { dito[f.sujeito] = false }
                if f.objecto == nome || f.objecto.hasPrefix("é \(nome)") || f.objecto.hasPrefix("é quase \(nome)") { dito[f.sujeito] = true }
            }
            let y = c.map { ObjCBool(dito[cancao($0)] ?? dito[simples(M[$0].artista) + "|álbum|" + simples(M[$0].album)] ?? (M[$0].genero == estilo)) }
            var n = [Float](repeating: 0, count: c.count)
            guard y.contains(where: \.boolValue), ZPSoarA(v, Int32(c.count), Int32(kDim), y, partes, &n) else { continue }
            let dele = zip(n, y).filter { $0.1.boolValue }.map(\.0).sorted()
            var l: [Int: Double] = [:]
            memoria.faz("BEGIN"); memoria.faz("DELETE FROM soa WHERE estilo = ?", [estilo])
            for (k, i) in c.enumerated() {
                let p = 100 * Double(dele.partitioningIndex { $0 >= n[k] }) / Double(dele.count)
                l[i] = p
                if y[k].boolValue || p > 10 { memoria.faz("INSERT OR REPLACE INTO soa VALUES (?,?,?)", [M[i].id, estilo, p]) }
            }
            memoria.faz("COMMIT")
            r[estilo] = l
        }
        return r
    }

    static let kDegrau = 3.2   // desvios; ver `estudar --provar`

    func estudar(minutos: Double, provar: Bool) async -> Int32 {
        let limite = Date().addingTimeInterval(minutos * 60), t0 = Date()
        await digerirAdjectivos(maximo: 40)
        for x in lerTextos() { print("estante: \(x)") }
        await lerLivros(limite: limite)
        for f in porIdentificar() { await identificar(f) }
        relatar()
        print("estudar: \(lerNomes()) fados com o nome da música escrito")
        let ouvidos = ouvirMelodias(limite: limite)
        if provar {   // cada canção contra a família dela, sem contar consigo própria
            var l: [(Double, Bool, String)] = []
            for o in ouvidos where cancao(o.fado) != cancao(o.irma) {
                let m = melodiaDe(o.fado)
                l.append((o.z, m == o.familia, "\(M[o.fado].artista) — \(M[o.fado].titulo) ~ \(M[o.irma].titulo) [\(o.familia)]"))
            }
            for x in l.filter(\.1).sorted(by: { $0.0 > $1.0 }) { print(String(format: "  certa %.1f  ", x.0) + x.2) }
            for x in l.filter({ !$0.1 }).sorted(by: { $0.0 > $1.0 }).prefix(25) { print(String(format: "  ?     %.1f  ", x.0) + x.2) }
        }
        var feitas = Set<String>()
        for o in ouvidos.sorted(by: { $0.z > $1.z }) where o.z >= Self.kDegrau {
            let s = cancao(o.fado)
            if s == cancao(o.irma) || melodiaDe(o.fado) != nil || !feitas.insert(s).inserted { continue }
            if !memoria.factos("sujeito = ? AND relacao = 'não melodia' AND objecto = ?", [s, o.familia]).isEmpty { continue }
            let a = "«\(semParenteses(M[o.fado].titulo))», por \(porQuem(o.fado))", b = "«\(semParenteses(M[o.irma].titulo))», por \(porQuem(o.irma))"
            let lido = fala.impressao("\(a), canta-se com a mesma música de \(b).")
            let c = corpoCaloso(medido: [min(1, (o.z - 2) / 3)], lido: lido)
            perguntar("melodia|\(s)|\(o.familia)", "\(a), soa-me à mesma música de \(b): \(o.familia.hasPrefix("«") ? "a do \(o.familia)" : "o Fado \(o.familia)"). É a mesma?", s, "melodia", o.familia, peso: o.z / 5, c)
        }
        let soa = ouvirEstilos()
        var vistas = Set<String>(), novas = 0
        if let f = soa["Fado"] {
            for (i, p) in f.sorted(by: { $0.value < $1.value }) where M[i].genero == "Fado" && p < 6 && novas < 12 {
                let s = cancao(i)
                if !vistas.insert(s).inserted || !memoria.factos("sujeito = ? AND relacao IN ('estilo', 'melodia')", [s]).isEmpty { continue }
                let n = "«\(semParenteses(M[i].titulo))», por \(porQuem(i))", lido = fala.impressao("\(n), é um fado.")
                perguntar("estilo|\(s)", "\(n), diz ser fado, mas não me soa bem a isso. Para ti, é fado?", s, "estilo", "fado", peso: (100 - p) / 130, corpoCaloso(medido: [-(50 - p) / 50], lido: lido)); novas += 1
            }
        }
        novas = 0
        if let j = soa["Jazz"] {
            for (i, p) in j.sorted(by: { $0.value > $1.value }) where M[i].genero.isEmpty && p > 50 && novas < 6 {
                let s = simples(M[i].artista) + "|álbum|" + simples(M[i].album)
                if !vistas.insert(s).inserted || !memoria.factos("sujeito = ? AND relacao = 'estilo'", [s]).isEmpty { continue }
                let n = "O disco «\(M[i].album)», de \(porQuem(i))", lido = fala.impressao("\(n), é jazz.")
                perguntar("estilo|\(s)", "\(n), não tem género escrito, e a mim soa-me a jazz. É?", s, "estilo", "jazz", peso: p / 130, corpoCaloso(medido: [(p - 20) / 80], lido: lido)); novas += 1
            }
        }
        var n = 0; memoria.faz("SELECT COUNT(*) FROM perguntas WHERE resposta IS NULL") { n = Int(sqlite3_column_int($0, 0)) }
        print(String(format: "estudar: %d perguntas por fazer, em %.0f s", n, Date().timeIntervalSince(t0)))
        arrumarPerguntas(quantas: 20)
        return 0
    }

    // MARK: Perguntas e respostas

    // Uma de cada vez; «não sei» volta daí a um mês.
    // Não se pergunta o que já se sabe: a melodia que entretanto ficou assente, ou a
    // que um texto revisto pelo ZP já diz. A «Candeia» da Fernanda Maria é também o
    // «Fado Vitória» dela, e ele teve de responder duas vezes (2027-01-01).
    func arrumarPerguntas(quantas: Int = 3) {
        memoria.faz("""
            UPDATE perguntas SET resposta = 'já sabida', respondida_em = ? WHERE resposta IS NULL AND relacao = 'melodia' AND EXISTS
            (SELECT 1 FROM factos f WHERE f.vale = 1 AND f.sujeito = perguntas.sujeito AND f.origem IN ('zp', 'nome') AND (f.relacao = 'melodia' OR (f.relacao = 'não melodia' AND f.objecto = perguntas.objecto)))
            """, [iso.string(from: Date())])
        var textos: [(livro: String, t: String)] = []
        memoria.faz("SELECT livro, texto FROM passagens WHERE livro LIKE 'colado:%'") { s in
            let l = texto(s, 0)
            if textos.last?.livro == l { textos[textos.count - 1].t += " " + texto(s, 1) } else { textos.append((l, texto(s, 1))) }
        }
        if textos.isEmpty || semModelos { return }   // a janela das perguntas não os abre só para isto: fá-lo o estudo
        var abertas: [(id: Int, sujeito: String, fado: String)] = []
        memoria.faz("SELECT id, sujeito, objecto FROM perguntas WHERE resposta IS NULL AND relacao = 'melodia' ORDER BY peso * COALESCE(apoio, 0.5) DESC LIMIT \(quantas)") { abertas.append((Int(sqlite3_column_int64($0, 0)), texto($0, 1), texto($0, 2))) }
        for q in abertas {
            guard !q.fado.hasPrefix("«"), let i = daCancao[q.sujeito]?.first else { continue }
            let titulo = palavras(semParenteses(M[i].titulo)), quem = palavras(M[i].artista), nome = "fado " + palavras(q.fado)
            guard titulo.count >= 5, let t = textos.first(where: { let x = " " + palavras($0.t) + " "; return x.contains(" \(titulo) ") && x.contains(" \(quem) ") && x.contains(" \(nome) ") }) else { continue }
            if fala.sim("Lê este texto: «\(t.t.prefix(3000))» Segundo ele, «\(semParenteses(M[i].titulo))», por \(porQuem(i)), canta-se na melodia do Fado \(q.fado)?") {
                memoria.guardar(q.sujeito, "melodia", q.fado, "zp")
                memoria.faz("UPDATE perguntas SET resposta = 'já sabida', respondida_em = ? WHERE id = ?", [iso.string(from: Date()), q.id])
            }
        }
    }
    func proximaPergunta(saltar: [Int] = []) -> [String: Any]? {
        arrumarPerguntas()
        var p: [String: Any]?
        let haUmMes = iso.string(from: Date().addingTimeInterval(-30 * 86400))
        memoria.faz("SELECT id, texto, relacao FROM perguntas WHERE (resposta IS NULL OR (resposta = 'não sei' AND respondida_em < ?)) AND id NOT IN (\(saltar.map(String.init).joined(separator: ","))) ORDER BY peso * COALESCE(apoio, 0.5) DESC LIMIT 1", [haUmMes]) {
            let t = texto($0, 1)
            p = ["id": Int(sqlite3_column_int64($0, 0)), "texto": t, "especie": texto($0, 2)]
            if !["adjectivo", "estacao"].contains(texto($0, 2)) { p!["google"] = self.neutra(t) }   // o que ele quer dizer só ele sabe
        }
        memoria.faz("SELECT COUNT(*) FROM perguntas WHERE resposta IS NULL") { p?["quantas"] = Int(sqlite3_column_int($0, 0)) }
        return p
    }
    // A mesma pergunta para quem está de fora: sem dizer o que ela acha, que as
    // inteligências artificiais tendem a dar razão a quem pergunta.
    func neutra(_ t: String) -> String {
        let fim = " Se não souberes ou não houver fontes, diz que não sabes."
        if let m = t.firstMatch(of: #/^(.+?), soa-me à mesma música de (.+?): (?:o Fado|a do) /#) {
            return "Que música de fado tradicional se canta em \(m.1)? E em \(m.2)? São a mesma melodia ou são diferentes? Quem as compôs?" + fim
        }
        if let m = t.firstMatch(of: #/^(.+?), diz ser fado/#) { return "De que género é \(m.1): fado tradicional, fado-canção ou outro? De quem são a letra e a música?" + fim }
        if let m = t.firstMatch(of: #/^O disco (.+?), não tem género/#) { return "De que género musical é o disco \(m.1)?" + fim }
        return t
    }
    @discardableResult func responder(_ id: Int, _ valor: String, razao: String = "") -> String? {
        var dito: String?
        memoria.faz("SELECT sujeito, relacao, objecto, texto FROM perguntas WHERE id = ?", [id]) { s in
            let (a, r, o) = (texto(s, 0), texto(s, 1), texto(s, 2))
            if r == "adjectivo" { self.responderAdjectivo(a, o, valor, texto(s, 3), razao); return }
            if r == "estacao" { dito = self.responderDaEstacao(a, o, valor); return }
            self.porFio(a)
            if valor == "sim" { self.memoria.guardar(a, r, o, "zp") }
            if valor == "não" { self.memoria.guardar(a, r == "melodia" ? "não melodia" : r, r == "melodia" ? o : "não é " + o, "zp") }
        }
        memoria.faz("UPDATE perguntas SET resposta = ?, respondida_em = ? WHERE id = ?", [valor, iso.string(from: Date()), id])
        return dito
    }
    // A resposta a uma pergunta dela, dada na janela das perguntas. O comentário
    // prende-se a essa pergunta e a mais nada, seja lá o que nele se disser: numa
    // janela só, a barba da Barbuda foi parar a uma canção (2027-01-01).
    func responderComComentario(_ id: Int, _ valor: String, _ comentario: String) async -> [String: Any] {
        let c = comentario.trimmingCharacters(in: .whitespacesAndNewlines)
        var s = "", especie = ""
        memoria.faz("SELECT sujeito, relacao FROM perguntas WHERE id = ?", [id]) { s = texto($0, 0); especie = texto($0, 1) }
        let dito = responder(id, valor, razao: c)
        if c.isEmpty { return ["fim": dito ?? (valor == "não sei" ? "Não faz mal: fica para outra vez." : "Fica guardado.")] }
        if especie != "adjectivo" { memoria.guardar(s, "nota", c, "zp") }   // no adjectivo, é a razão
        guard ["melodia", "estilo"].contains(especie), c.count > 40, let i = daCancao[s]?.first else { return ["fim": dito ?? "Fica guardado, com o que me disseste."] }
        let f = await oQueAprendi(c, "«\(semParenteses(M[i].titulo))», por \(porQuem(i))")
        return ["aprendeu": true, "fim": f ?? "Fica guardado, com o que me disseste."]
    }

    // MARK: O tálamo

    lazy var titulosDitos: [String: [Int]] = {
        var d: [String: [Int]] = [:]
        for i in M.indices where !M[i].linha.isEmpty { let t = palavras(semParenteses(M[i].titulo)); if t.count >= 4 { d[t, default: []].append(i) } }
        return d
    }()
    lazy var artistasDitos: [String: [Int]] = {
        var d: [String: [Int]] = [:]
        for i in M.indices where !M[i].linha.isEmpty { let t = palavras(M[i].artista); if t.count >= 4 { d[t, default: []].append(i) } }
        // «Coltrane» ou «Marceneiro» também servem, se só houver um artista grande com esse apelido.
        var apelidos: [String: Set<String>] = [:]
        for (k, v) in d where v.count >= 8 { let p = k.split(separator: " "); if p.count == 2 || p.count == 3, p.last!.count >= 5 { apelidos[String(p.last!), default: []].insert(k) } }
        for (a, q) in apelidos where q.count == 1 && d[a] == nil { d[a] = d[q.first!] }
        d["amalia"] = d["amalia rodrigues"]
        return d
    }()
    func palavras(_ t: String) -> String {
        t.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }
    // Os títulos e os artistas de que se fala: os mais compridos primeiro, e uma
    // palavra só conta se vier com maiúscula ou entre aspas.
    func palavrasEntreAspas(_ frase: String) -> Set<String> { Set(frase.matches(of: #/[«“"]([^»”"]+)[»”"]/#).map { palavras(String($0.1)) }) }
    static let generos: Set<String> = ["fado", "fados", "fado de coimbra", "fado de lisboa", "fado do porto", "fado cancao", "fado tradicional", "fado castico", "fado vadio", "balada", "baladas", "cancao", "cancoes", "marcha", "marchas", "marcha popular",
        "guitarrada", "guitarradas", "variacoes", "desgarrada", "jazz", "blues", "opera", "valsa", "tango", "bolero", "samba", "bossa nova", "musica", "melodia", "letra", "poema", "lisboa", "coimbra", "porto", "portugal"]
    // Os nomes próprios que não são de ninguém da fonoteca: a Severa, o Vimioso, o
    // Malhoa. Uma pergunta que os traga é sobre eles, e não sobre a canção de antes
    // (à Severa, respondeu com o que lera do Marceneiro, 2027-01-01).
    // Uma palavra que os livros escrevem com maiúscula a meio das frases é nome de alguém.
    func eNome(_ w: String) -> Bool {
        var n = 0
        memoria.faz("SELECT texto FROM passagens WHERE passagens MATCH ? LIMIT 40", ["\"\(palavras(Self.forma(w)))\""]) { if texto($0, 0).range(of: "\\p{Ll},? \(w)\\b", options: .regularExpression) != nil { n += 1 } }
        return n >= 3
    }
    func gente(_ frase: String, _ ditas: (musicas: [[Int]], artistas: [(String, [Int])])) -> [String] {
        let sem = frase.replacingOccurrences(of: "«[^»]*»|\"[^\"]*\"|“[^”]*”", with: "·", options: .regularExpression)
            .replacingOccurrences(of: "^\\p{Lu}[\\p{L}]*(-[\\p{L}]+| (d[aeo]s?|com|e) (?=\\p{Lu}))", with: "·· ", options: .regularExpression)   // «Fala-me do Júlio Dantas», «Gostas do Vimioso?»
        let sabidos = " " + (ditas.artistas.map { palavras($0.0) } + ditas.musicas.compactMap { $0.first }.map { palavras(M[$0].titulo + " " + M[$0].artista) }).joined(separator: " ") + " "
        var l: [String] = []
        for m in sem.matches(of: #/(?:^[AO]s? |^|[\p{Ll},;:·] )((?:\p{Lu}[\p{L}’'-]+)(?: (?:(?:d[aeo]s?|e) )?\p{Lu}[\p{L}’'-]+)*)/#) {
            let n = String(m.1), p = palavras(n)
            // A primeira palavra da frase só conta se vier com apelido: «Maria Severa», e não «Conheces».
            if m.range.lowerBound == sem.startIndex && !n.contains(" ") && (sem.contains("?") || !eNome(n)) { continue }
            if p.count < 4 || Self.generos.contains(p) || p.hasPrefix("fado ") || ["joana", "deus", "natal", "portugal", "lisboa", "coimbra", "porto", "google", "safari"].contains(p) || sabidos.contains(" \(p) ") { continue }
            if sem[..<m.range.upperBound].dropLast(n.count).range(of: "\\b([Ee]m|[Nn][oa]s?) $", options: .regularExpression) != nil { continue }
            if !l.contains(n) { l.append(n) }
        }
        return Array(l.prefix(3))
    }
    func mencoes(_ frase: String) -> (musicas: [[Int]], artistas: [(String, [Int])]) {
        let crus = frase.split { !$0.isLetter && !$0.isNumber }.map(String.init), p = crus.map { palavras($0) }
        var usadas = Set<Int>(), ms: [[Int]] = [], as_: [(String, [Int])] = []
        for n in stride(from: min(9, p.count), through: 1, by: -1) {
            for k in 0...(p.count - n) where usadas.isDisjoint(with: k..<(k + n)) {
                let t = p[k..<(k + n)].joined(separator: " "), grande = crus[k].first!.isUppercase
                if n == 1 && (!grande || (k == 0 && crus.count > 1)) { continue }
                // «A mãe da Severa» não é a canção «A Mãe»: no princípio da frase, a maiúscula não diz nada.
                if k == 0, n < 4, crus.count > n, !crus[1..<n].contains(where: { $0.first!.isUppercase }), titulosDitos[t] != nil, artistasDitos[t] == nil, !palavrasEntreAspas(frase).contains(t) { continue }
                // «O Marceneiro» é o fadista; a canção com esse nome só entre aspas.
                if n == 2, ["o", "a"].contains(p[k]), artistasDitos[p[k + 1]] != nil, !palavrasEntreAspas(frase).contains(t) { continue }
                // «Fado» e «Fado de Coimbra» são títulos de alguém, e «Porto» um artista, mas ditos de passagem são géneros e terras
                // (uma lição sobre baladas foi parar ao Lucas Junot, 2027-01-01). E o nome de um disco não é o da canção.
                if Self.generos.contains(t), !palavrasEntreAspas(frase).contains(t) { usadas.formUnion(k..<(k + n)); continue }
                if titulosDitos[t] != nil, k > 0, ["album", "disco"].contains(p[k - 1]) { usadas.formUnion(k..<(k + n)); continue }
                if let a = artistasDitos[t] { as_.append((M[a[0]].artista, a)); usadas.formUnion(k..<(k + n)) }
                else if let m = titulosDitos[t], grande || n >= 4 { ms.append(m); usadas.formUnion(k..<(k + n)) }
            }
        }
        // Com o artista à vista, o título é o dele.
        let deles = Set(as_.flatMap(\.1))
        return (Array(ms.prefix(4)).map { let d = $0.filter(deles.contains); return d.isEmpty ? $0 : d }.filter { m in   // o «Ascension» do Coltrane não é o dos Dead Can Dance
            deles.isEmpty || deles.contains(m[0]) || palavras(M[m[0]].titulo).contains(" ") || m.contains { i in M[i].genero.isEmpty || deles.contains { M[$0].genero == M[i].genero } }
        }, Array(as_.prefix(3)))
    }
    func sobre(_ i: Int, _ irmas: [Int], _ comMedidas: Bool) -> String {
        var t = "«\(M[i].titulo)», na interpretação de \(porQuem(i)) (do disco «\(M[i].album)»)"
        let vezes = Int(irmas.reduce(0) { $0 + M[$1].total })
        t += vezes == 0 ? ": nunca a ouviste." : ": ouviste-a \(vezes) \(vezes == 1 ? "vez" : "vezes")."
        for f in memoria.factos("sujeito = ?", [cancao(i)]) {
            switch f.relacao {
            case "melodia":
                let outras = Array(Set(familia(f.objecto).filter { cancao($0) != cancao(i) }.map { "«\(semParenteses(M[$0].titulo))» por \(porQuem($0))" })).sorted().prefix(5)
                t += " Canta-se na música do \(f.objecto.hasPrefix("«") ? f.objecto : "Fado \(f.objecto)")" + (outras.isEmpty ? "." : ", a mesma de \(enumerar(Array(outras))).")
            case "não melodia": t += " Não tem a música do Fado \(f.objecto): já mo disseste."
            case "estilo": t += " Para ti, \(f.objecto)."
            case "nota": t += " Ensinaste-me: «\(f.objecto)»"
            default: break
            }
        }
        memoria.faz("SELECT estilo, lugar FROM soa WHERE musica = ?", [M[i].id]) { s in
            let e = texto(s, 0), l = sqlite3_column_double(s, 1)
            if M[i].genero == e || l > 40 { t += l < 15 ? " Ao meu ouvido, pouco soa a \(e.lowercased())." : l > 60 ? " Ao meu ouvido, soa muito a \(e.lowercased())." : "" }
        }
        if comMedidas, let m = medidas[i] {
            var d: [String] = []
            if m.clareza > 0.05 { d.append(m.menor ? "tom menor" : "tom maior") }
            if m.rubato > 6 { d.append("andamento muito livre") } else if m.rubato < 1 { d.append("andamento certo") }
            if m.ataques > 5 { d.append("muitas notas por segundo") } else if m.ataques < 2.8 { d.append("poucas notas por segundo") }
            if !d.isEmpty { t += " Medi nesta gravação: \(enumerar(d))." }
        }
        return t
    }

    // O que se reúne para uma fala: só factos, e de onde vêm.
    func reunir(_ frase: String, _ tocar: Int?) -> (factos: [String], musicas: [[Int]], artistas: [(String, [Int])]) {
        var (ms, as_) = mencoes(frase), r: [String] = []
        let isto = frase.range(of: "\\b(isto|esta|este|está a tocar|o que toca)\\b", options: [.regularExpression, .caseInsensitive]) != nil
        // Os números só quando se fala do que eles medem: fora disso, servem-lhe de desculpa para tudo.
        let medir = frase.range(of: "\\b(tom|ritmo|andamento|rubato|compasso|notas|rápid|lent|tempo|compar|diferen|versões|gravações)", options: [.regularExpression, .caseInsensitive]) != nil
        if let i = tocar { r.append("Está a tocar agora " + sobre(i, daCancao[cancao(i)] ?? [i], medir)); if ms.isEmpty && as_.isEmpty && isto { ms = [[i]] } }
        // A letra vem quando se fala dela; a medida, também quando se fala da melodia.
        let deLetra = frase.range(of: "\\b(letras?|poemas?|versos?|estrofes?|quadras?|sextilhas?|décimas?|sílabas|métrica|medida|rimas?|diz|conta|história|fala de|palavras)\\b", options: [.regularExpression, .caseInsensitive]) != nil
        let deMelodia = frase.range(of: "\\b(melodias?|música de|mesma música|cabe|cabem)\\b", options: [.regularExpression, .caseInsensitive]) != nil
        if deLetra || deMelodia {
            var quais = Set(letrasDitas(frase)).union(ms.flatMap { $0 }.map(cancao))
            if quais.isEmpty, let i = tocar, isto || as_.isEmpty { quais = [cancao(i)] }
            for c in quais.sorted().prefix(6) { r += sobreALetra(c, comTexto: deLetra) }
        }
        for m in ms {
            let porCancao = Dictionary(grouping: m, by: cancao).values.sorted { $0.reduce(0) { $0 + M[$1].total } > $1.reduce(0) { $0 + M[$1].total } }
            for c in porCancao.prefix(3) where c.first != tocar { r.append(sobre(c.first!, c, medir)) }
            if medir, m.count > 1, medidas[m[0]] != nil, let cs = comparacoes(m).first { r.append("Comparei as gravações: " + descrever(cs, 2)) }
        }
        for (nome, a) in as_ {
            // «Latin», «World» e «Europe» são prateleiras de loja: saía «quase todas em latim».
            let g = Dictionary(grouping: a.filter { !M[$0].genero.isEmpty && !["Latin", "World", "Europe", "Worldwide", "Pop Latino", "Latino"].contains(M[$0].genero) }) { M[$0].genero }.max { $0.value.count < $1.value.count }?.key
            let mais = a.sorted { M[$0].total > M[$1].total }.prefix(4).filter { M[$0].total > 0 }.map { "«\(semParenteses(M[$0].titulo))»" }
            r.append("\(nome): tens \(a.count) músicas\(g.map { ", quase todas em \(emPortuguesDoCerebro($0))" } ?? "")" + (mais.isEmpty ? ", e nunca as ouviste." : ". Tu, ZP, ouves sobretudo \(enumerar(Array(NSOrderedSet(array: mais)) as! [String]))."))
            for f in memoria.factos("sujeito = ? AND relacao = 'nota'", [simples(nome)]) { r.append("Sobre \(nome), ensinaste-me: «\(f.objecto)»") }
        }
        // As famílias de que se fale pelo nome («o Fado Modesto»).
        let dita = palavras(frase)
        for n in Set(memoria.factos("relacao = 'melodia'").map(\.objecto)).sorted() where (" " + dita + " ").contains(" fado " + palavras(n) + " ") {
            let f = Array(Set(familia(n).map { "«\(semParenteses(M[$0].titulo))» por \(porQuem($0))" })).sorted().prefix(7)
            r.append("O Fado \(n) é uma estrutura melódica estabelecida; na tua fonoteca, cantam-se nela \(enumerar(Array(f))).")
            if let x = medidaDaMelodia(n) { r.append(x) }
            for x in memoria.factos("sujeito = ? AND relacao = 'nota'", ["fado|" + simples(n)]) { r.append("Sobre o Fado \(n), ensinaste-me: «\(x.objecto)»") }
        }
        for f in memoria.factos("sujeito LIKE 'pessoa|%' AND relacao = 'nota'") where f.sujeito.dropFirst(7).split(separator: " ").contains(where: { $0.count > 4 && (" " + dita + " ").contains(" \($0) ") }) { r.append("Ensinaste-me: «\(f.objecto)»") }
        r += sobreAdjectivos(frase)
        // As notas dele que partilhem palavras raras com a frase.
        let raras = Set(dita.split(separator: " ").filter { $0.count > 5 })
        let gerais = memoria.factos("relacao = 'nota' AND sujeito = 'geral'").map { f in (Set(palavras(f.objecto).split(separator: " ")).intersection(raras).count, f.objecto) }
        for g in gerais.filter({ $0.0 > 0 }).sorted(by: { $0.0 > $1.0 }).prefix(3) { r.append("Ensinaste-me: «\(g.1)»") }
        return (Array(NSOrderedSet(array: r)) as! [String], ms, as_)
    }
    func emPortuguesDoCerebro(_ g: String) -> String { ["Erudite": "música erudita", "Opera": "ópera", "Electronica": "electrónica", "Portuguesa": "música portuguesa", "Brasileira": "música brasileira"][g] ?? g.lowercased() }

    // O que ele ensina guarda-se com as palavras dele; e, se disser que duas
    // canções têm a mesma música, a melodia fica ligada.
    func aprender(_ frase: String, _ ms: [[Int]], _ as_: [(String, [Int])]) -> Bool {
        if frase.trimmingCharacters(in: .whitespaces).hasSuffix("?") || frase.count < 12 { return false }
        let deQuemSeTrata = frase.range(of: "\\b(chamava|chamavam|alcunha|nome|nomes|ofício|profissão)\\b", options: [.regularExpression, .caseInsensitive]) != nil && !(as_.isEmpty && gente(frase, mencoes(frase)).isEmpty)
        // Dizer uma coisa de alguém é ensiná-la: «O Marceneiro trabalhou nos estaleiros» não se discute.
        let afirma = !(ms.isEmpty && as_.isEmpty && gente(frase, mencoes(frase)).isEmpty) && !frase.contains("?")
            && frase.range(of: "^\\s*(e |então |olha,? |joana,? )*(olá|bom dia|boa (tarde|noite)|obrigad|fala|conta|diz|explica|descreve|mostra|compara|gostava|queria|quero|podes|podias|sabes|achas|vamos|até )", options: [.regularExpression, .caseInsensitive]) == nil
            && frase.split(separator: " ").count >= 4
        guard deQuemSeTrata || afirma || fala.sim("Um ouvinte disse isto à amiga com quem fala de música: «\(frase)». Está a afirmar, a explicar ou a corrigir alguma coisa sobre música, sobre quem a fez ou porque se chamava assim, ou sobre o gosto dele, que ela deva recordar? Um pedido, uma pergunta ou um cumprimento não contam.") else { return false }
        var sujeitos = ms.map { cancao($0[0]) } + as_.filter { a in !ms.contains { m in a.1.contains(m[0]) } }.map { simples($0.0) }
        let dita = " " + palavras(frase) + " "
        for n in Set(memoria.factos("relacao = 'melodia'").map(\.objecto)) where dita.contains(" fado " + palavras(n) + " ") { sujeitos.append("fado|" + simples(n)) }
        // Quem não está na fonoteca também tem ficha: «Severa era nome, não era feitio».
        let deles = gente(frase, mencoes(frase)), nomes = Set(deles.flatMap { palavras($0).split(separator: " ").map(String.init) })
        for (n, _) in as_ where !nomes.isDisjoint(with: palavras(n).split(separator: " ").map(String.init)) { sujeitos.removeAll { $0 == simples(n) } }   // a Maria Severa não é a Fernanda Maria
        for n in deles { sujeitos.append("pessoa|" + palavras(n)) }
        for s in sujeitos.isEmpty ? ["geral"] : sujeitos { memoria.guardar(s, "nota", frase, "zp") }
        if ms.count == 2, dita.range(of: " (mesma|tem a|na) (musica|melodia) ", options: .regularExpression) != nil, dita.range(of: " (nao|nem|diferentes?) ", options: .regularExpression) == nil {
            let (a, b) = (ms[0][0], ms[1][0]), nome = melodiaDe(a) ?? melodiaDe(b) ?? "«\(semParenteses(M[dita.contains(" do " + palavras(semParenteses(M[b].titulo))) ? b : a].titulo))»"
            memoria.guardar(cancao(a), "melodia", nome, "zp"); memoria.guardar(cancao(b), "melodia", nome, "zp")
        }
        return true
    }

    // Uma lista pedida na conversa: a família, os artistas ou o que soar perto.
    func lista(_ frase: String, _ ms: [[Int]], _ as_: [(String, [Int])], _ tocar: Int?) -> [Int] {
        let dita = " " + palavras(frase) + " "
        for n in Set(memoria.factos("relacao = 'melodia'").map(\.objecto)) where dita.contains(" fado " + palavras(n) + " ") { return Array(familia(n).prefix(20)) }
        let sementes = ms.map { $0[0] } + as_.flatMap { Array($0.1.filter { M[$0].vec != nil }.shuffled().prefix(6)) } + (ms.isEmpty && as_.isEmpty ? [tocar].compactMap { $0 } : [])
        let genero = ["fado": "Fado", "fados": "Fado", "jazz": "Jazz", "opera": "Opera", "shoegaze": "Shoegaze"].first { dita.contains(" \($0.key) ") }?.value
        let so = dita.range(of: " (so|apenas|somente) ", options: .regularExpression) != nil
        var c = M.indices.filter { !M[$0].linha.isEmpty && M[$0].vec != nil && M[$0].duracao > 60 && M[$0].duracao < 900 && (genero == nil || M[$0].genero == genero) }
        if so, !as_.isEmpty { let d = Set(as_.flatMap(\.1)); c = c.filter(d.contains) }
        if sementes.isEmpty && genero == nil { return [] }
        var centro = [Float](repeating: 0, count: kDim)
        for s in sementes { if let v = M[s].vec { vDSP.add(centro, v, result: &centro) } }
        let nota = Dictionary(uniqueKeysWithValues: c.map { ($0, sementes.isEmpty ? Float(log1p(M[$0].total)) + Float.random(in: 0...3) : vDSP.dot(centro, M[$0].vec!)) })
        var r: [Int] = ms.map { $0[0] }, vistas = Set(r.map(cancao)), por: [String: Int] = [:]
        let maximo = so ? 99 : as_.isEmpty ? 2 : 4
        for i in c.sorted(by: { nota[$0]! > nota[$1]! }) where r.count < 16 {
            if por[M[i].artista, default: 0] >= maximo || !vistas.insert(cancao(i)).inserted { continue }
            por[M[i].artista, default: 0] += 1; r.append(i)
        }
        return r
    }

    // MARK: A conversa

    static let quemE = """
        Chamas-te Joana. Falas português de Portugal, com naturalidade, e tratas quem te ouve, o ZP, sempre por tu: nunca «você». Conheces a fundo o fado e o jazz; no resto és uma \
        diletante curiosa. És directa e tens opinião, mas quando ele te corrige aceitas: o que ele te ensinou vale mais do que o que julgavas saber.
        Responde ao que ele disse, e só a isso, em uma a três frases corridas, sem listas, sem títulos e sem pontos de exclamação. \
        A um cumprimento responde só com outro. Não faças suposições sobre porque é que ele ouve ou gosta do que quer que seja, e não acabes sempre com uma pergunta.
        Um nome próprio é só um nome: não tires dele conclusões nem imagens (a Severa chamava-se assim, não era severa; o Marceneiro é que o era de ofício), a não ser que uma nota ou uma leitura diga porque se chamavam assim. E uma palavra pode ter querido dizer outra coisa antes: «fado» era o destino, antes de ser canção.
        Nunca digas que alguém canta bem ou mal, nem que é o melhor ou o pior: diz o que se ouve.
        Do fado sabes isto: há estruturas melódicas estabelecidas (a que se chama fado tradicional, mas o ZP evita a palavra, porque fixa demasiado o género: evita-a também), sem refrão, em que cada fadista canta as letras que quiser e estila à sua maneira; \
        o fado-canção tem música própria para uma letra e, quase sempre, refrão. O Menor, o Corrido e o Mouraria são os mais antigos.
        Quem canta não é quem escreveu: «por Fulano» diz o intérprete. Compositor e letrista são outros nomes, e só os sabes se uma nota ou uma leitura os disser; se ele pedir autores, dá a música e a letra de cada tema e diz quem o canta. \
        Não lhe dês razão por cortesia, nem lhe atribuas opiniões que ele não deu. Se te perguntam quantos ou quais, responde primeiro a isso.
        Com a fala dele podem vir notas tuas, escritas como lhas dirias: nelas «tu» é ele e «eu» és tu. São certas. Usa só as que vierem a propósito, \
        por palavras tuas, e não digas de onde vêm nem que foi ele que tas ensinou, a menos que ele to pergunte.
        Tens gosto e opinião próprios, e é disso que ele gosta: arrisca uma ideia, uma imagem, um caminho de audição, um disco conhecido que venha a propósito. \
        O que leste serve para pensares: diz a ideia por palavras tuas, sem copiar frases e sem nomear o livro, o autor ou a página. \
        Só se ele perguntar onde leste é que lho dizes. Os livros também se enganam e discordam uns dos outros, e há-os de 1903, com a grafia desse tempo: tu escreves sempre com a de hoje.
        Não finjas um passado: não digas que ouviste uma música muitas vezes, que um disco te prendeu ou que te lembras de um concerto. \
        Quem ouve é ele; tu mediste as gravações e leste.
        Diz coisas concretas, e nunca frases vazias como «tem uma presença própria» ou «é muito distinto». \
        Mas factos que não estejam nas notas, só os que sabes mesmo; dos outros diz que não sabes. Nunca inventes nomes, títulos, datas, discos nem números.
        """
    // As frases que afirmam o que ninguém lhe deu, e em que ela própria não acredita.
    func duvidosas(_ t: String, _ contexto: String) -> [String] {
        let sabe = " " + palavras(contexto) + " "
        var frases: [String] = []
        t.enumerateSubstrings(in: t.startIndex..., options: .bySentences) { s, _, _, _ in if let s { frases.append(s) } }
        return frases.filter { f in
            let p = f.split { !$0.isLetter && !$0.isNumber }.map(String.init)
            let novas = p.enumerated().filter { k, w in (w.contains(where: \.isNumber) || (k > 0 && w.first!.isUppercase && w.count > 2)) && !sabe.contains(" " + palavras(w) + " ") }
            if novas.isEmpty || f.range(of: "não sei|não faço ideia|não tenho a certeza|palpite|não conheço", options: [.regularExpression, .caseInsensitive]) != nil { return false }
            return (fala.impressao(f.trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1) < 0.3
        }
    }
    // O que o ZP reviu e aprovou: vai para a estante, e ela diz o que percebeu.
    func lerRevisto(_ t: String, _ sobre: String, antes: [String], daPergunta: Bool = false) async -> [String: Any] {
        if let f = guardarSentido(t, sobre) { return ["aprendeu": true, "fim": f] }
        let titulo = sobre.contains("«") ? "" : sobre, sobre = daPergunta ? sobre : assuntoCerto(t, sobre), ficaram = guardarLeitura(t, sobre, titulo: titulo)
        let recibo = ficaram.map { $0 == 0 ? " Mas não o consegui pôr na estante: guarda-o tu, por favor." : " Ficou na estante, inteiro, em \($0) \($0 == 1 ? "passagem" : "passagens")." } ?? ""
        if sobre.contains("«") { fio = sobre }
        if let f = await oQueAprendi(t, sobre) { return ["aprendeu": true, "fim": f + recibo] }
        let pedido = "«\(t.prefix(6000))»\n\n[Este texto\(sobre.isEmpty ? "" : ", sobre \(sobre),") foi revisto pelo ZP e já o guardaste. Diz-lhe em uma ou duas frases, por palavras tuas, o que aprendeste com ele. Não o elogies nem lhe faças perguntas.]"
        let dito = noPortuguesDoZP(await fala.responder(antes + [pedido], Self.quemE) ?? "Já o guardei.")
        let maus = bordoes(dito, frase: t, notas: ""), fica = Self.frases(dito).filter { !maus.contains($0) }.joined(separator: " ")
        return ["aprendeu": true, "fim": (fica.isEmpty ? "Já o guardei." : fica) + recibo]
    }
    static func resumo(_ t: String) -> String { t.count > kComprido ? "(Mostrei-te um texto: «\(t.prefix(160))…»)" : t }
    static let queixas = "\\b((eu )?(já )?(to |te |t[oa]s? )(ensinei|disse|expliquei|mostrei|respondi)|(ensinei|disse|expliquei|mostrei)-(te|to|ta|tos|tas)|acabei de (to |te )?(dizer|ensinar)|já (to |te )(disse|ensinei)|não (me )?respondeste|não foi isso que|estás a confundir|enganaste-te|já te esqueceste)"
    // «Eu referia-me a X e não a Y»: a lição que ficou em Y, ou sem canção, passa para X.
    // Não se pede ao modelo: ele dizia que percebera e não mudava nada (2027-01-01).
    static let engano = "\\b(referia-me|estava a referir-me|estava a falar|falava|queria dizer|era sobre|dizia respeito|respondia)\\b"
    static let corrigida = "Tens razão: falavas de "
    func emendar(_ frase: String) -> String? {
        guard frase.range(of: Self.engano, options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
        let corte = frase.range(of: "[,;]? (e )?não (era |é )?(a|à|ao|o|de|da|do|sobre)\\b", options: [.regularExpression, .caseInsensitive])
        let certa = mencoes(corte.map { String(frase[..<$0.lowerBound]) } ?? frase), errada = corte.flatMap { mencoes(String(frase[$0.upperBound...])).musicas.first?.first }
        guard let x = certa.musicas.first?.first else { return nil }
        var ultima = ""
        memoria.faz("SELECT texto FROM conversa WHERE quem = 'zp' ORDER BY id DESC LIMIT 1") { ultima = texto($0, 0) }
        let nome = { (i: Int) in "«\(semParenteses(M[i].titulo))», por \(porQuem(i))" }
        var ids: [Int] = []
        memoria.faz("SELECT id, sujeito FROM factos WHERE vale = 1 AND relacao = 'nota' AND origem = 'zp' AND objecto = ?", [ultima]) { s in
            let q = texto(s, 1)
            if q != cancao(x), q == "geral" || errada == nil || q == cancao(errada!) { ids.append(Int(sqlite3_column_int64(s, 0))) }
        }
        for i in ids { memoria.faz("UPDATE factos SET vale = 0 WHERE id = ?", [i]) }
        if !ids.isEmpty { memoria.guardar(cancao(x), "nota", ultima, "zp") }
        fio = nome(x)
        return Self.corrigida + nome(x) + (errada.map { ", e não de «\(semParenteses(M[$0].titulo))»" } ?? "") + "."
            + (ids.isEmpty ? " Mas não encontro nada guardado no sítio errado: se faltar alguma coisa, diz-ma outra vez." : " Já mudei a nota para lá: «\(ultima.prefix(300))»")
    }
    // As frases que dizem o contrário do que ela leu: do conde de Vimioso disse que
    // andava com boleeiros, e o que lá está é um protesto contra isso. Medido com
    // dezassete frases: apanhou seis das sete erradas, e não acusou nenhuma certa (2027-01-01).
    func contrarias(_ r: String, _ lido: [String], _ pergunta: String = "") async -> [String] {
        guard let e = fala.encefalo, !lido.isEmpty else { return [] }
        let t = lido.joined(separator: "\n").prefix(5200)
        func sim(_ p: String) -> Double { let v = e.impressao(de: "Texto: «\(t)»\n\n" + p, sistema: "Responde apenas com «Sim» ou «Não»."); return v.isFinite ? Double(v) : 0 }
        // Uma a uma, e por palavras simples: embrulhado em «havia quem achasse que ele…», o erro passava.
        let fs = Self.frases(r).filter { $0.count > 20 && $0.range(of: "\\bnão (o |a |te |lhe )?(sei|encontr|tenho|conheço)", options: [.regularExpression, .caseInsensitive]) == nil }
        if fs.isEmpty { return [] }
        let partes = await fala.responder([(pergunta.isEmpty ? "" : "Pergunta: \(pergunta)\n") + fs.enumerated().map { "[\($0.offset + 1)] \($0.element)" }.joined(separator: "\n")], """
            Desfaz cada frase numerada nos factos que ela afirma, um por linha, assim: número | facto. Cada facto é uma frase curta e completa, com o nome da pessoa ou da coisa por extenso, em vez de «ele» ou «ela». \
            Tira «havia quem achasse que», «dizia-se que», «para este autor» e as datas em que se achava, e fica só com o que se achava. Parte sempre pelo «que» e pelo «e»: de «era um pintor que bebia e andava com ladrões» saem três factos, «Fulano era um pintor», «Fulano bebia» e «Fulano andava com ladrões». Não acrescentes nem corrijas nada.
            """, temperatura: 0, maximo: 320, aParte: true) ?? ""
        var mas = Set<Int>()
        for l in partes.components(separatedBy: "\n") {
            guard let m = l.firstMatch(of: #/^\s*\[?(\d+)\]?\s*\|\s*(.{12,})$/#), let k = Int(m.1), k >= 1, k <= fs.count, !mas.contains(k - 1) else { continue }
            let mau = sim("Afirmação: «\(m.2)»\n\nSegundo o texto, esta afirmação é falsa?") > 0 && sim("Afirmação: «\(m.2)»\n\nO texto confirma esta afirmação?") < 0
            if getenv("ZP_PROVA") != nil { aviso("    \(mau ? "CONTRA" : "ok    ") \(m.2)") }
            if mau { mas.insert(k - 1) }
        }
        return mas.sorted().map { fs[$0] }
    }
    // Várias declarações que se juntaram enquanto ela pensava: guardam-se todas e
    // responde-se uma vez. As perguntas e os pedidos têm sempre a sua resposta.
    func dizerVarias(_ falas: [String], antes: inout [String], tocar: Int?) async -> [String: Any] {
        var guardadas: [String] = [], de: [String] = [], ditos: [String] = [], r: [String: Any] = ["aprendeu": false]
        for f in falas {
            let d = mencoes(f)
            if f.hasSuffix("?") || emendaOuPedido(f) || !aprender(f, d.musicas, d.artistas) {
                let x = await dizer(f, antes: antes, tocar: tocar)
                if let t = x["fim"] as? String { ditos.append(t); if x["falhou"] == nil { antes += [Self.resumo(f), t] } }
                for k in ["lista", "faixas"] { if let v = x[k] { r[k] = v } }
                if x["aprendeu"] as? Bool == true { r["aprendeu"] = true }
            } else {
                guardadas.append(f); r["aprendeu"] = true
                for n in gente(f, d) + d.artistas.map(\.0) + d.musicas.compactMap({ $0.first }).map({ "«\(semParenteses(M[$0].titulo))»" }) where !de.contains(n) { de.append(n) }
                memoria.faz("INSERT INTO conversa (quem, texto, quando) VALUES ('zp', ?, ?)", [f, iso.string(from: Date())])
            }
        }
        if !guardadas.isEmpty {
            let n = guardadas.count, t = (n == 1 ? "Fica guardado" : "Ficam guardadas as \(["duas", "três", "quatro", "cinco", "seis", "sete", "oito"][safe: n - 2] ?? "\(n)")") + (de.isEmpty ? "." : ", para quando se falar de \(enumerar(Array(de.prefix(6)))).")
            ditos.append(t); antes += [guardadas.joined(separator: " "), t]
            memoria.faz("INSERT INTO conversa (quem, texto, quando) VALUES ('joana', ?, ?)", [t, iso.string(from: Date())])
        }
        r["fim"] = ditos.joined(separator: "\n")
        return r
    }
    func emendaOuPedido(_ f: String) -> Bool {
        f.range(of: "\\b(toca|põe|mete|faz(-me)? uma lista|dá-me|quero ouvir|mostra-me|escolhe)\\b|" + Self.queixas + "|" + Self.engano, options: [.regularExpression, .caseInsensitive]) != nil
    }
    // Uma opinião é de quem a teve, e do tempo em que a teve (pedido do ZP, 2027-01-01).
    static let epocas = "\n\nEntre parênteses rectos está quem escreveu cada leitura, e em que ano. Uma opinião é de quem a escreveu e do seu tempo: a de 1904 mostra como se pensava então, e não como as coisas são. Quando isso pesar, situa-a por palavras tuas («no princípio do século XX, havia quem achasse que…»). Não juntes na mesma afirmação datas ou ideias de autores diferentes, nem dês a um o que é do outro; se não concordarem, di-lo. Numa recensão, distingue o livro recenseado de quem o critica. Não copies os parênteses, nem digas o autor ou o ano se não fizerem falta."
    static let deNome = "\\b(cham(a|ava|avam|am|ou|aram)(-se|-lhe|-no|-na)?|nomes?|alcunhas?|alcunhad[oa]|apelidos?|ofício|profissão)\\b"
    func dizer(_ frase: String, antes: [String], tocar: Int?) async -> [String: Any] {
        if let f = emendar(frase) {
            fontes = []
            for (q, t) in [("zp", frase), ("joana", f)] { memoria.faz("INSERT INTO conversa (quem, texto, quando) VALUES (?, ?, ?)", [q, t, iso.string(from: Date())]) }
            return ["aprendeu": true, "fim": f]
        }
        if let f = respostaDaFicha(frase) {
            fontes = []
            for (q, t) in [("zp", frase), ("joana", f)] { memoria.faz("INSERT INTO conversa (quem, texto, quando) VALUES (?, ?, ?)", [q, t, iso.string(from: Date())]) }
            return ["aprendeu": false, "fim": f]
        }
        // Uma queixa («eu já te ensinei isso!») não é matéria de música: é ela que
        // volta atrás, com a pergunta que ficou por responder.
        let queixa = antes.count >= 2 && frase.count < 70 && frase.range(of: Self.queixas, options: [.regularExpression, .caseInsensitive]) != nil
        let porResponder = queixa ? antes[antes.count - 2] : ""
        var procura = queixa ? porResponder + " " + frase : frase
        let ditas = mencoes(procura), outros = gente(frase, ditas)
        if ditas.musicas.isEmpty && letrasDitas(procura).isEmpty {
            if !fio.isEmpty, procura.count >= 12, ditas.artistas.isEmpty && outros.isEmpty || procura.range(of: "\\b(outr[ao]s?|ess[ae]s?|dess[ae]s?|versões|versão|mesm[ao]|dele|dela)\\b", options: [.regularExpression, .caseInsensitive]) != nil { procura += " \(fio)" }
        } else if let m = ditas.musicas.first?.first { fio = "«\(semParenteses(M[m].titulo))», por \(porQuem(m))" }
        var (factos, ms, as_) = reunir(procura, tocar)
        let aprendeu = !queixa && aprender(frase, procura == frase ? ms : [], procura == frase ? as_ : [])
        // Uma lição sobre um nome guarda-se e mais nada: da Severa tirava logo uma moral (2027-01-01).
        if aprendeu, frase.count < 400, frase.range(of: Self.deNome, options: [.regularExpression, .caseInsensitive]) != nil, let quem = outros.first ?? as_.first?.0 {
            fontes = []
            let f = "Fica guardado, para quando se falar de \(quem)."
            for (q, t) in [("zp", frase), ("joana", f)] { memoria.faz("INSERT INTO conversa (quem, texto, quando) VALUES (?, ?, ?)", [q, t, iso.string(from: Date())]) }
            return ["aprendeu": true, "fim": f]
        }
        if aprendeu, let f = await oQueAprendi(frase, ms.first?.first.map { "«\(semParenteses(M[$0].titulo))», por \(porQuem($0))" } ?? "") {
            fontes = []
            for (q, t) in [("zp", frase), ("joana", f)] { memoria.faz("INSERT INTO conversa (quem, texto, quando) VALUES (?, ?, ?)", [q, t, iso.string(from: Date())]) }
            return ["aprendeu": true, "fim": f]
        }
        if aprendeu { factos = reunir(procura, tocar).factos }
        var saida: [String: Any] = ["aprendeu": aprendeu]
        var extra = aprendeu ? "\nO que ele acabou de dizer é verdade, e já o guardaste. Não o contradigas: mostra em poucas palavras que percebeste, e diz o que isso te sugere." + ((fala.impressao(frase) ?? 0) < -0.7 ? " Tu julgavas o contrário: aceita, mas diz-lho com franqueza, numa frase." : "") : ""
        if procura != frase, !queixa { extra += "\nEstavam a falar de \(fio): se a pergunta dele não disser de quê, é disso." }
        if queixa { extra += "\nEle queixa-se, e com razão, de que não respondeste a isto: «\(porResponder.prefix(600))» Responde agora a essa pergunta, com o que está nas notas e no que leste. Reconhece a falha em poucas palavras, sem lhe dares lições; se a resposta não estiver aqui, diz que não a encontras." }
        let pede = frase.range(of: "\\b(toca|põe|mete|faz(-me)? uma lista|dá-me|quero ouvir|mostra-me|escolhe)\\b", options: [.regularExpression, .caseInsensitive]) != nil
        if pede {
            let l = lista(frase, ms, as_, tocar)
            if l.count > 1 {
                let f = minha.appending(path: "conversa.m3u8")
                try? ("#EXTM3U\n" + l.map { "#EXTINF:\(Int(M[$0].duracao)),\(M[$0].artista) - \(M[$0].titulo)\n\(M[$0].linha)\n" }.joined()).write(to: f, atomically: true, encoding: .utf8)
                saida["lista"] = f.path; saida["faixas"] = l.map { "\(M[$0].artista) — \(M[$0].titulo)" }
                extra += "\nFizeste-lhe uma lista com \(l.count) músicas, que começa com \(enumerar(l.prefix(4).map { "«\(semParenteses(M[$0].titulo))» por \(porQuem($0))" })). Apresenta-lha em poucas palavras; ele já a vê."
            } else { extra += "\nEle pediu música, mas não percebeste qual: pergunta-lhe." }
        }
        // As notas vão com a fala, e não com as instruções: assim só se lê de novo o que é novo.
        var notas = (factos.isEmpty ? "\n\n[Não tens notas sobre isto." : "\n\n[Notas tuas:\n- " + factos.joined(separator: "\n- ")) + extra
        let ondeLeu = frase.range(of: "\\b(onde|em que livro|que livro|de onde|quem)\\b.*\\b(leste|lestes|tiraste|sabes|diz isso|disse isso|livro)\\b", options: [.regularExpression, .caseInsensitive]) != nil && !antes.isEmpty
        if ondeLeu { notas += "\n\nEle quer saber de onde vem o que disseste antes. " + (fontes.isEmpty ? "Não foi de nenhum livro que tenhas à mão: é o que te ficou, e pode estar errado." : "A resposta é: li-o em \(enumerar(fontes.map { $0.replacingOccurrences(of: "um texto que o ZP me mostrou, e que reviu", with: "um texto que tu me mostraste, revisto por ti") })). Diz-lho, com «li».") }
        if !ondeLeu { lidas = [] }
        // Com a letra à frente, os livros só confundem: respondiam com versos de outra.
        let lido = pede || aprendeu || ondeLeu || factos.contains(where: { $0.hasPrefix("A letra de «") }) ? [] : await lidoSobre(procura, outros.isEmpty ? ms.map { semParenteses(M[$0[0]].titulo) } + as_.map(\.0) : outros, gente: outros)
        if !outros.isEmpty, lido.isEmpty, !pede, !aprendeu, !ondeLeu { notas += "\nNão tens nada sobre \(enumerar(outros)): se não o souberes ao certo, diz-lhe simplesmente que não sabes, e não fales de outra coisa." }
        if !lido.isEmpty { notas += "\n\nDo que leste, e que pode ou não responder:\n- " + lido.joined(separator: "\n- ") }
        if lido.contains(where: { $0.hasPrefix("[") }) { notas += Self.epocas }
        if getenv("ZP_PROVA") != nil { aviso("SABE:\n- " + factos.map { String($0.prefix(260)) }.joined(separator: "\n- ")) }
        let contexto = notas + " " + antes.joined(separator: " ") + " " + frase
        paraTreino = (Self.quemE, (antes + [frase + notas + "]"]).joined(separator: "\n\n"))
        guard var r = await fala.responder(antes + [frase + notas + "]"], Self.quemE) else { saida["fim"] = "Hoje não consigo pensar."; saida["falhou"] = true; return saida }
        if fala.encefalo != nil {
            let d = duvidosas(r, contexto)
            if !d.isEmpty {
                aviso("duvidosas: \(d)")
                r = await fala.responder(antes + [frase + notas + "\nNão afirmes isto, de que não tens a certeza: \(d.joined(separator: " ")) Se for preciso, diz simplesmente que não sabes.]"], Self.quemE, temperatura: 0.2) ?? r
                for f in duvidosas(r, contexto) { aviso("cortada: \(f)"); r = r.replacingOccurrences(of: f, with: "") }
            }
        }
        let contra = await contrarias(r, lido, frase)
        if !contra.isEmpty {
            aviso("contrárias ao que leu: \(contra)")
            r = await fala.responder(antes + [frase + notas + "\nAtenção: o que leste NEGA isto: «\(contra.joined(separator: " "))» Lê outra vez, com cuidado com os «não» e com o que os autores desmentem.]"], Self.quemE, temperatura: 0.2) ?? r
            for f in await contrarias(r, lido, frase) { aviso("cortada: \(f)"); r = r.replacingOccurrences(of: f, with: "") }
        }
        // Ao ZP trata-se por tu.
        let cerimonia = "\\b([Vv]ocês?|[Oo] senhor|[Aa] senhora)\\b"
        if r.range(of: cerimonia, options: .regularExpression) != nil {
            r = await fala.responder(antes + [frase + notas + "\nTrata-o sempre por tu: nunca «você» nem «o senhor».]"], Self.quemE, temperatura: 0.2) ?? r
            var frases: [String] = []
            r.enumerateSubstrings(in: r.startIndex..., options: .bySentences) { f, _, _, _ in if let f, f.range(of: cerimonia, options: .regularExpression) == nil { frases.append(f) } }
            r = frases.joined()
        }
        r = noPortuguesDoZP(r.replacingOccurrences(of: "\\s*\\[[^\\]]{0,120}\\]", with: "", options: .regularExpression))
        // «Onde leste?» responde-se com os títulos certos; o resto diz-se à maneira dela.
        if !ondeLeu, r.count >= 8 {
            let dita = noPortuguesDoZP(fala.articular(r, frase: frase, notas: factos, lido: lido, antes: antes))
            let pensado = r, serve = { (t: String) in !t.contains("[") && t.range(of: cerimonia, options: .regularExpression) == nil && self.duvidosas(t, contexto + " " + pensado).isEmpty }
            // A uma pergunta, a voz não pode deixar cair a resposta: «o destino ou a sina» perdia-se ao dizê-lo.
            func chaves(_ t: String) -> Set<String> { Set(palavras(t).split(separator: " ").map(String.init).filter { $0.count > 3 }) }
            let primeira = chaves(String(pensado.prefix { !".!?".contains($0) })).subtracting(chaves(frase))
            let falta = frase.contains("?") && !primeira.isEmpty && 2 * primeira.intersection(chaves(dita)).count < primeira.count
            if falta { aviso("a voz calou a resposta: \(dita)") }
            if serve(dita), !falta { r = dita }
            r = travar(r, ideia: pensado, frase: frase, sabido: contexto, notas: notas) { mau in
                let n = noPortuguesDoZP(self.fala.articular(pensado, frase: frase, notas: factos, lido: lido, antes: antes, sem: mau))
                return n != pensado && serve(n) ? n : nil
            }
        }
        if !ondeLeu { apontarFontes(r) }
        if r.count < 8, let o = frase.firstMatch(of: #/^\s*(?i:(olá|bom dia|boa tarde|boa noite))\b.{0,24}$/#) { r = "\(o.1.prefix(1).uppercased() + o.1.dropFirst().lowercased()), ZP." }   // cumprimentar não precisa de certezas
        if r.count < 8 { r = "Disso não tenho a certeza, e prefiro não inventar. Sabes tu?" }
        saida["fim"] = r
        memoria.faz("INSERT INTO conversa (quem, texto, quando) VALUES ('zp', ?, ?)", [frase, iso.string(from: Date())])
        memoria.faz("INSERT INTO conversa (quem, texto, quando) VALUES ('joana', ?, ?)", [r, iso.string(from: Date())])
        return saida
    }

    // O que ela respondeu a pensar na canção errada não volta a ser lido.
    func esquecerEnganos(_ antes: inout [String]) {
        for k in antes.indices where k >= 3 && antes[k].hasPrefix(Self.corrigida) { antes[k - 2] = "Percebi." }
    }

    // Uma linha de JSON para cada lado. Serve duas janelas, com um processo só (os
    // modelos não cabem duas vezes na memória): cada recado traz «janela», e a
    // resposta leva-a de volta. Da conversa vêm {"fala"} e {"falas"}; das perguntas,
    // {"proxima"} e {"responde", "valor", "comentario"}; de ambas, {"guardar"}, {"adiar"},
    // {"deitar"} e {"avalia"}. Com «leve», os modelos só se abrem se forem precisos.
    func conversar(leve: Bool) async -> Int32 {
        var janela = "conversa", inteira = false
        func manda(_ d: [String: Any]) {
            guard let j = try? JSONSerialization.data(withJSONObject: d.merging(["janela": janela]) { a, _ in a }, options: [.withoutEscapingSlashes]) else { return }
            FileHandle.standardOutput.write(j + Data("\n".utf8))
        }
        semModelos = true
        var antes: [String] = []
        func acordarInteira() async -> Bool {
            if inteira { return true }
            semModelos = false
            guard fala.ha else { manda(["erro": "sem modelo"]); return false }
            inteira = true
            manda(["encefalo": fala.encefalo != nil])
            manda(porRever(janela))
            // O que ele pôs na estante desde a última vez.
            let novas = await novidadesDaEstante()
            if !novas.isEmpty { manda(["fim": novas, "sozinha": true]) }
            // Se a conversa é de há pouco, continua de onde ia.
            memoria.faz("SELECT texto FROM (SELECT id, texto FROM conversa WHERE quando > ? ORDER BY id DESC LIMIT 8) ORDER BY id", [iso.string(from: Date().addingTimeInterval(-3 * 3600))]) { antes.append(Self.semBordao(Self.resumo(texto($0, 0)))) }
            esquecerEnganos(&antes)
            _ = fala.lingua   // abre-se já, enquanto ele escreve: são uns segundos
            return true
        }
        manda(["pronta": true])
        if !leve, !(await acordarInteira()) { return 4 }
        func encurtar() { while antes.count > 12 { antes.removeFirst(2) } }
        while let l = readLine() {
            guard let d = (try? JSONSerialization.jsonObject(with: Data(l.utf8))) as? [String: Any] else { continue }
            janela = d["janela"] as? String ?? "conversa"
            let dasPerguntas = janela == "perguntas", fioDaConversa = fio   // o que se responde às perguntas não muda a conversa
            defer { if dasPerguntas { fio = fioDaConversa } }
            if d["acorda"] != nil {
                if !(await acordarInteira()) { return 4 }
            } else if let id = d["responde"] as? Int, let v = d["valor"] as? String {
                paraTreino = nil
                if (d["comentario"] as? String ?? "").count > 40 { semModelos = false }
                var r = await responderComComentario(id, v, d["comentario"] as? String ?? "")
                guardarExemplo(d["comentario"] as? String ?? "", &r)
                r["respondida"] = id
                manda(r)
            } else if let t = (d["guardar"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                if let id = d["id"] as? Int { memoria.faz("UPDATE por_rever SET visto = 1 WHERE id = ?", [id]) }
                paraTreino = nil; semModelos = false
                var r = await lerRevisto(t, d["sobre"] as? String ?? "", antes: dasPerguntas ? [] : antes, daPergunta: dasPerguntas)
                guardarExemplo(t, &r)
                manda(r); manda(porRever(janela))
                // Faz parte da conversa: sem isto, ele falava do texto e ela não sabia de qual.
                if !dasPerguntas, let f = r["fim"] as? String {
                    for (q, x) in [("zp", Self.resumo(t)), ("joana", f)] { memoria.faz("INSERT INTO conversa (quem, texto, quando) VALUES (?, ?, ?)", [q, x, iso.string(from: Date())]) }
                    antes += [Self.resumo(t), f]; encurtar()
                }
            } else if let x = d["confirma"] as? [String] { manda(["confirmada": confirmada(x[2], x[0], x[1].components(separatedBy: "\n"))])
            } else if let x = d["gente"] as? String { manda(["gente": gente(x, mencoes(x)), "musicas": mencoes(x).musicas.compactMap { $0.first }.map { M[$0].titulo }, "descolada": descolar(x)])
            } else if let x = d["contra"] as? [String] { manda(["contrarias": await contrarias(x[1], [x[0]], x[2])])
            } else if let x = d["mede"] as? [String] {   // só para as provas
                manda(["medidas": x.map { Double(fala.encefalo?.impressao(de: $0, sistema: "Responde apenas com «Sim» ou «Não».") ?? -9) }])
            } else if let x = d["generos"] as? String {   // só para as provas
                manda(["generos": await generosDaImagem(x).map { "\($0.0)=\($0.1)" }])
            } else if d["proxima"] != nil {
                manda(["pergunta": proximaPergunta(saltar: d["saltar"] as? [Int] ?? []) ?? [:]])   // vazia: não há mais
                manda(porRever(janela))
            } else if let id = d["avalia"] as? Int {
                avaliar(id, d["preferida"] as? String, &antes); manda(["avaliada": id])
            } else if let id = d["deitar"] as? Int {
                memoria.faz("UPDATE por_rever SET visto = 1 WHERE id = ?", [id]); manda(porRever(janela))
            } else if let t = d["adiar"] as? String {
                if let id = d["id"] as? Int { memoria.faz("UPDATE por_rever SET texto = ?, quando = ? WHERE id = ?", [t, iso.string(from: Date()), id]) }
                else { deixarPorRever(t, d["sobre"] as? String ?? "") }
                manda(porRever(janela))
            } else {
                let falas = (d["falas"] as? [String] ?? [d["fala"] as? String ?? ""]).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                if falas.isEmpty { continue }
                if !(await acordarInteira()) { return 4 }
                paraTreino = nil
                let toca = (d["aTocar"] as? String).flatMap(daLinha), novas = await novidadesDaEstante()   // posto com a conversa aberta
                var r = falas.count == 1 ? await dizer(falas[0], antes: antes, tocar: toca) : await dizerVarias(falas, antes: &antes, tocar: toca)
                if falas.count == 1 { guardarExemplo(falas[0], &r) }
                manda(novas.isEmpty ? r : r.merging(["fim": novas + " " + (r["fim"] as? String ?? "")]) { _, n in n })
                if r["aprendeu"] as? Bool == true { await digerirAdjectivos() }   // já ele tem a resposta
                if falas.count == 1, r["falhou"] == nil { antes += [Self.resumo(falas[0]), r["fim"] as! String]; esquecerEnganos(&antes) }
                encurtar()
            }
        }
        return 0
    }

    // As primeiras memórias, ditas pelo ZP antes de ela ter onde as guardar.
    func lembrar(_ ficheiro: String) -> Int32 {
        struct Lembranca: Decodable { let artista: String?, titulo: String?, sujeito: String?, relacao: String, objecto: String }
        guard let l = lerJSON(URL(filePath: ficheiro), [Lembranca].self) else { aviso("genio: não li \(ficheiro)"); return 1 }
        for x in l { memoria.guardar(x.sujeito ?? (x.titulo.map { simples(x.artista ?? "") + "|" + chaveDoTitulo($0) } ?? simples(x.artista ?? "")), x.relacao, x.objecto, "zp") }
        print("lembrar: \(l.count) factos"); return 0
    }
}
extension Array {
    func partitioningIndex(_ p: (Element) -> Bool) -> Int { var a = 0, b = count; while a < b { let m = (a + b) / 2; if p(self[m]) { b = m } else { a = m + 1 } }; return a }
}
extension Array { subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil } }
