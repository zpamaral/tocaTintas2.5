//  genio.swift — o génio do tocaTintas (pedido do ZP a 2026-12-31).
//
//  São dois. O que ouve aprende, com as audições, o que costuma cair bem, e com
//  o Mac sossegado compõe sequências, troca-lhes as faixas milhares de vezes e
//  fica com as melhores. O que fala é o modelo de linguagem da Apple, que corre
//  neste Mac: dá um nome a cada proposta e diz porquê, só com os factos que lhe
//  passam. Nada sai daqui, e nada se escreve na fonoteca nem na pasta Listas:
//  as propostas são ficheiros M3U8 na pasta de dados da aplicação.
//
//    genio propor PASTA [--faixas 20] [--mudo] [--par N]
//    genio aprender TEXTO --saida LICAO.json [--origem ENDEREÇO] [--titulo TÍTULO]
//                            lê uma página que lhe mostraram e escreve o que percebeu, para se aprovar
//    genio comparar PASTA [--titulo T] [--artista A]
//                            as canções de que há várias leituras, e no que diferem
//    genio retrato PASTA --genero G | --artista A | --lista L
//                            o idioma: em que se afasta do resto da fonoteca
//    genio provar PASTA      quanto acerta: aprende com três semanas e adivinha as três seguintes
//
//  PASTA é a da fonoteca (com .fonoteca.sqlite, .mapa-do-catalogo.sqlite e Listas/).
//  Compila-se com o genio/compilar.sh, para Resources/.

import Accelerate
import CryptoKit
import Foundation
import FoundationModels
import SQLite3

setvbuf(stdout, nil, _IOLBF, 0)
let kDim = 512
let agora = Date()
func dia(_ d: Date) -> Double { d.timeIntervalSince1970 / 86400 }
let hoje = dia(agora)
let iso = ISO8601DateFormatter()
// AAAA-MM-DD ou AAAA-MM-DDThh:mm:ssZ, à mão: o ISO8601DateFormatter levava vinte
// segundos a ler as datas todas. Só o dia conta como meio-dia.
func diaDoTexto(_ s: String) -> Double? {
    let u = Array(s.utf8)
    guard u.count >= 10 else { return nil }
    func n(_ a: Int, _ k: Int) -> Int { u[a..<(a + k)].reduce(0) { $0 * 10 + Int($1) - 48 } }
    let m = n(5, 2), a = n(0, 4) - (m <= 2 ? 1 : 0), era = a / 400, ae = a - era * 400
    let da = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + n(8, 2) - 1
    let d = era * 146097 + ae * 365 + ae / 4 - ae / 100 + da - 719468
    return Double(d) + (u.count >= 19 ? Double(n(11, 2) * 3600 + n(14, 2) * 60 + n(17, 2)) / 86400 : 0.5)
}
func lerJSON<T: Decodable>(_ u: URL, _ t: T.Type) -> T? { (try? Data(contentsOf: u)).flatMap { try? JSONDecoder().decode(t, from: $0) } }
func escreverJSON<T: Encodable>(_ v: T, _ u: URL) {
    let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    if let d = try? e.encode(v) { try? d.write(to: u, options: .atomic) }
}
func aviso(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }

// MARK: - Base de dados (só leitura)

final class Base {
    var db: OpaquePointer?
    init?(_ caminho: String) {
        guard sqlite3_open_v2(caminho, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(db, 20000)
    }
    deinit { sqlite3_close(db) }
    func cada(_ sql: String, _ f: (OpaquePointer) -> Void) {
        var s: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK, let s else {
            aviso("genio: \(String(cString: sqlite3_errmsg(db))) — \(sql)"); return
        }
        while sqlite3_step(s) == SQLITE_ROW { f(s) }
        sqlite3_finalize(s)
    }
}
func texto(_ s: OpaquePointer, _ c: Int32) -> String { sqlite3_column_text(s, c).map { String(cString: $0) } ?? "" }
func vector(_ s: OpaquePointer, _ c: Int32) -> [Float]? {
    guard sqlite3_column_bytes(s, c) == kDim * 2, let p = sqlite3_column_blob(s, c) else { return nil }
    let meios = p.assumingMemoryBound(to: Float16.self)
    var v = (0..<kDim).map { Float(meios[$0]) }
    let n = max(vDSP.sumOfSquares(v).squareRoot(), 1e-6)
    vDSP.divide(v, n, result: &v)
    return v
}

// MARK: - O que se sabe de cada música

struct Musica {
    var id = "", artista = "", album = "", titulo = "", genero = "", linha = ""
    var duracao = 0.0, total = 0.0, chegada = Double.infinity
    var vec: [Float]? = nil
    var audicoes: [Double] = []            // datadas, no tocaTintas
    var antigas: [(Double, Double)] = []   // (dia, quantas), do histórico da Apple
    var listas: [Int] = []
    var gesto = 0.0
    var ultima: Double { max(audicoes.max() ?? -.infinity, antigas.map(\.0).max() ?? -.infinity) }
}
func chaveDoTitulo(_ t: String) -> String {
    var s = t.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    for p in ["[\\(\\[].*?[\\)\\]]", "\\s+-\\s+.*$", "[^\\p{L}\\p{N}]+"] {
        s = s.replacingOccurrences(of: p, with: "", options: .regularExpression)
    }
    return s.isEmpty ? t : s
}

let args = CommandLine.arguments
guard args.count >= 3, ["propor", "provar", "aprender", "comparar", "retrato", "estudar", "conversar", "lembrar"].contains(args[1]) else {
    aviso("uso: genio propor|provar PASTA [--faixas 20] [--mudo] [--par N]\n     genio aprender TEXTO --saida LICAO.json [--origem ENDEREÇO]\n     genio comparar PASTA [--titulo T] [--artista A]\n     genio retrato PASTA --genero G | --artista A | --lista L\n     genio estudar PASTA [--minutos N] [--provar]\n     genio conversar PASTA   (JSON, uma linha de cada vez)\n     genio lembrar PASTA FACTOS.json"); exit(2)
}
func opcaoDeTexto(_ n: String) -> String? { args.firstIndex(of: n).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
func opcao(_ n: String, _ d: Int) -> Int { args.firstIndex(of: n).flatMap { $0 + 1 < args.count ? Int(args[$0 + 1]) : nil } ?? d }
let pasta = args[2], quantas = max(8, opcao("--faixas", 20)), mudo = args.contains("--mudo")
let par = opcao("--par", 1)
if par <= 1 && args[1] != "conversar" { setpriority(PRIO_DARWIN_PROCESS, 0, PRIO_DARWIN_BG) }   // cede a quem toca e a quem grava
let dados = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "tocaTintas")
let minha = dados.appending(path: "genio")

// MARK: - As lições

// Uma lição é uma página que o ZP mostrou à Joana (nunca vai ela buscá-las). Não
// se guarda o texto: ficam os discos, os termos que a crítica usa para cada um
// e de onde fala quem escreve. O que o modelo disser que lá está só vale se
// estiver mesmo no texto.
struct Disco: Codable { var artista: String, album: String; var lugar: Int?; var termos: [String] }
struct Licao: Codable { var titulo: String, origem: String, quando: String, vies: [String], discos: [Disco]; var percebi: String }
func simples(_ t: String) -> String {
    String(t.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).unicodeScalars
        .filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
}
@Generable struct DiscoLido {
    @Guide(description: "The artist, exactly as written") var artista: String
    @Guide(description: "The album title, exactly as written") var album: String
    @Guide(description: "Two to five short terms the critic uses to describe this album's sound or place in history, each one to three words, copied exactly from the text") var termos: [String]
}
@Generable struct TermosLidos {
    @Guide(description: "Three to five expressions, one to four words each, that describe how this record sounds or its place in history, copied exactly from the text. No names of people, bands or songs.") var termos: [String]
}
@Generable struct PaginaLida {
    @Guide(description: "Every album that has its own entry in this passage. Empty if there is none. Never albums only mentioned in passing.") var discos: [DiscoLido]
}
@Generable struct ViesLido {
    @Guide(description: "O título principal da lista ou do artigo, copiado tal como está escrito (não o subtítulo)") var titulo: String
    @Guide(description: "Duas ou três frases curtas em português de Portugal: de que ponto de vista escreve o autor, que critérios assume e o que essa visão favorece ou deixa de fora, só com base no texto") var vies: [String]
}
func aprender(_ ficheiro: String) async -> Int32 {
    guard let k = args.firstIndex(of: "--saida"), k + 1 < args.count, let t = try? String(contentsOfFile: ficheiro, encoding: .utf8) else {
        aviso("genio: falta o texto ou a saída"); return 2
    }
    guard SystemLanguageModel.default.isAvailable else { aviso("genio: o modelo de linguagem da Apple não está disponível"); return 4 }
    let origem = args.firstIndex(of: "--origem").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? ""
    let linhas = t.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    let tudo = simples(t)
    // Aos bocados, que o modelo lê pouco de cada vez; as últimas linhas de cada
    // um repetem-se no seguinte, para um disco não ficar separado do seu texto.
    var bocados: [String] = [], b: [String] = [], tamanho = 0
    for l in linhas {
        if tamanho + l.count > 3000, !b.isEmpty {
            bocados.append(b.joined(separator: "\n"))
            b = Array(b.suffix(2)).filter { $0.count < 200 }; tamanho = b.reduce(0) { $0 + $1.count }
        }
        b.append(String(l.prefix(3000))); tamanho += l.count
    }
    if !b.isEmpty { bocados.append(b.joined(separator: "\n")) }
    if bocados.count > 60 { aviso("genio: texto comprido de mais; leio o princípio"); bocados = Array(bocados.prefix(60)) }
    var discos: [Disco] = [], onde: [String: Int] = [:], falhados = 0
    let ordem = "You extract album entries from music criticism. Copy names and terms exactly as they appear in the text. Never add anything from your own knowledge."
    // O título de um disco vem com o artista: na mesma linha curta, ou em duas
    // seguidas. Sem isto o produtor de um disco passava por autor dele, e o
    // título da página por álbum.
    let curtas = linhas.map { $0.count < 200 ? simples($0) : "" }
    let cabeca = linhas.prefix(40).filter { $0.count < 160 }.joined(separator: "\n")
    func juntos(_ a: String, _ l: String) -> Bool {
        curtas.indices.contains { i in
            guard curtas[i].contains(a) else { return false }
            if curtas[i].contains(a + l) || curtas[i].contains(l + a) || curtas[i].contains(l + "by" + a) { return true }
            return curtas[i] == a && ((i + 1 < curtas.count && curtas[i + 1].hasPrefix(l)) || (i > 0 && curtas[i - 1].hasPrefix(l)))
        }
    }
    var fila = bocados, partes = 0
    // Uma lista arrumada tem um cabeçalho curto por disco, «Artista: Álbum», e o
    // texto a seguir. Aí os nomes lêem-se sem o modelo, que a ler dois discos de
    // cada vez saltava um em cada dois (26 de 50 na do Pitchfork): só se lhe
    // pedem os termos, disco a disco.
    var entradasDaLista: [(Int, String, String)] = []
    for (i, l) in linhas.enumerated() where l.count < 140 && !l.hasPrefix("Listen") {
        guard let m = l.firstMatch(of: #/^(?:\d{1,3}[.)]\s*)?(.{1,60}?)(?::\s+|\s+[–—-]\s+)[“"‘']?(.{1,80}?)[”"’']?(?:\s*\(\d{4}\))?$/#),
              linhas[(i + 1)..<min(i + 6, linhas.count)].contains(where: { $0.count > 200 }) else { continue }
        entradasDaLista.append((i, String(m.1), String(m.2)))
    }
    if entradasDaLista.count >= 5 {
        fila = []
        for (k, e) in entradasDaLista.enumerated() {
            let fim = k + 1 < entradasDaLista.count ? entradasDaLista[k + 1].0 : min(e.0 + 12, linhas.count)
            let corpo = String(linhas[(e.0 + 1)..<fim].filter { $0.count > 100 }.joined(separator: "\n").prefix(5000)), aqui = simples(corpo)
            partes += 1
            let t = try? await LanguageModelSession(instructions: ordem).respond(to: corpo, generating: TermosLidos.self, options: GenerationOptions(samplingMode: .greedy)).content
            if t == nil { falhados += 1 }
            let chave = simples(e.1) + "|" + simples(e.2)
            if onde[chave] != nil { continue }
            onde[chave] = discos.count
            discos.append(Disco(artista: e.1, album: e.2, lugar: nil, termos: (t?.termos ?? []).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                .filter { let c = simples($0); return c.count > 3 && c.count < 40 && aqui.contains(c) && !chave.contains(c) }))
        }
    }
    while !fila.isEmpty {
        let x = fila.removeFirst()
        partes += 1
        guard let r = try? await LanguageModelSession(instructions: ordem).respond(to: x, generating: PaginaLida.self, options: GenerationOptions(samplingMode: .greedy)).content else {
            // Comprido de mais ou recusado: tenta-se em duas metades.
            let ls = x.components(separatedBy: "\n")
            if x.count > 900, ls.count > 1 { fila.insert(contentsOf: [ls[..<(ls.count / 2)].joined(separator: "\n"), ls[(ls.count / 2)...].joined(separator: "\n")], at: 0); partes -= 1 }
            else { falhados += 1 }
            continue
        }
        let aqui = simples(x)
        for d in r.discos {
            let a = simples(d.artista), l = simples(d.album)
            guard !a.isEmpty, !l.isEmpty, aqui.contains(a), aqui.contains(l), juntos(a, l) else { continue }
            let termos = d.termos.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                .filter { let k = simples($0); return k.count > 3 && k.count < 40 && k != a && k != l && aqui.contains(k) }
            if let i = onde[a + "|" + l] { for t in termos where !discos[i].termos.contains(t) { discos[i].termos.append(t) } } else {
                onde[a + "|" + l] = discos.count
                discos.append(Disco(artista: d.artista, album: d.album, lugar: nil, termos: termos))
            }
        }
    }
    guard !discos.isEmpty else { aviso("genio: não encontrei discos nesta página"); return 3 }
    // O lugar só se houver um número à volta do nome, em ordem.
    for i in discos.indices {
        guard let l = linhas.firstIndex(where: { let s = simples($0); return s.contains(simples(discos[i].artista)) && s.contains(simples(discos[i].album)) && $0.count < 200 }) else { continue }
        for c in [linhas[l], l > 0 ? linhas[l - 1] : "", l + 1 < linhas.count ? linhas[l + 1] : ""] {
            if let m = c.firstMatch(of: #/^#?(\d{1,3})(?:[.:)º°\s]|$)/#), let n = Int(m.1), n > 0 { discos[i].lugar = n; break }
        }
    }
    let lugares = discos.compactMap(\.lugar)
    if Set(lugares).count < discos.count / 2 { for i in discos.indices { discos[i].lugar = nil } }
    let v = try? await LanguageModelSession(instructions: "És uma ouvinte exigente. Lês crítica musical e dizes de que ponto de vista fala quem escreve. Não inventas nada que não esteja no texto.")
        .respond(to: "TÍTULOS:\n" + cabeca + "\n\nTEXTO:\n" + linhas.filter { $0.count > 160 }.prefix(8).joined(separator: "\n").prefix(4500), generating: ViesLido.self).content
    let numeros = { (t: String) in Set(t.split { !$0.isNumber }.map(String.init)) }
    var vies = (v?.vies ?? []).filter { numeros($0).isSubset(of: numeros(t)) }
    let porArtista = Dictionary(grouping: discos) { simples($0.artista) }.values.filter { $0.count > 1 }.sorted { $0.count > $1.count }.prefix(3)
    if !porArtista.isEmpty { vies.append("Insiste nos mesmos: " + porArtista.map { "\($0[0].artista) (\($0.count) discos)" }.joined(separator: ", ") + ".") }
    // O título que o Safari dá traz a página e o nome do sítio atrás: «… | Page 5 | Pitchfork».
    let dado = args.firstIndex(of: "--titulo").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }?.components(separatedBy: " | ").first ?? ""
    let titulo = !dado.isEmpty ? dado : v.flatMap { tudo.contains(simples($0.titulo)) && !$0.titulo.isEmpty ? $0.titulo : nil } ?? String(linhas[0].prefix(90))
    var contas: [String: Int] = [:]; for d in discos { for t in Set(d.termos) { contas[t, default: 0] += 1 } }
    let comuns = contas.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(8).map(\.key)
    var percebi = "Li «\(titulo)». Percebi \(discos.count) discos" + (lugares.isEmpty || discos[0].lugar == nil ? "" : ", com o lugar de cada um") + ".\n"
    if !comuns.isEmpty { percebi += "Aprendi estes termos: " + comuns.joined(separator: ", ") + ".\n" }
    if !vies.isEmpty { percebi += "De onde falam: " + vies.joined(separator: " ") + "\n" }
    if falhados > 0 { percebi += "Houve \(falhados) de \(partes) partes que não consegui ler.\n" }
    let licao = Licao(titulo: titulo, origem: origem, quando: ISO8601DateFormatter().string(from: Date()), vies: vies, discos: discos, percebi: percebi)
    escreverJSON(licao, URL(filePath: args[k + 1]))
    print(percebi)
    for d in discos { print("  \(d.lugar.map { "\($0). " } ?? "")\(d.artista) — \(d.album): \(d.termos.joined(separator: ", "))") }
    return 0
}
if args[1] == "aprender" { exit(await aprender(pasta)) }
let licoes: [Licao] = ((try? FileManager.default.contentsOfDirectory(at: minha.appending(path: "licoes"), includingPropertiesForKeys: nil)) ?? [])
    .filter { $0.pathExtension == "json" }.compactMap { lerJSON($0, Licao.self) }

nonisolated(unsafe) let base: Base = { if let b = Base(pasta + "/.fonoteca.sqlite") { return b }; aviso("genio: não abri a base de dados"); exit(1) }()
nonisolated(unsafe) var M: [Musica] = []
var indice: [String: Int] = [:], doCaminho: [String: Int] = [:], doPid: [String: Int] = [:]
base.cada("SELECT id, artista, album, titulo, duracao, criada_em, (SELECT n FROM contagens c WHERE c.musica = m.id) FROM musicas m") { s in
    var m = Musica()
    m.id = texto(s, 0); m.artista = texto(s, 1); m.album = texto(s, 2); m.titulo = texto(s, 3)
    m.duracao = sqlite3_column_double(s, 4)
    m.total = sqlite3_column_double(s, 6)
    // A base de dados nasceu em Outubro de 2026: antes disso, «criada_em» não diz nada.
    if let d = diaDoTexto(texto(s, 5)), d > diaDoTexto("2026-10-20")! { m.chegada = d }
    indice[m.id] = M.count; M.append(m)
}
base.cada("SELECT f.musica, f.caminho, g.genero FROM ficheiros f LEFT JOIN generos g ON g.caminho = f.caminho WHERE f.caminho IS NOT NULL ORDER BY f.formato = 'flac'") { s in
    guard let i = indice[texto(s, 0)] else { return }
    let c = texto(s, 1)
    var st = stat()
    guard stat(c, &st) == 0 else { return }
    doCaminho[c.precomposedStringWithCanonicalMapping] = i
    M[i].linha = c
    if !texto(s, 2).isEmpty { M[i].genero = texto(s, 2) }
    M[i].chegada = min(M[i].chegada, Double(st.st_birthtimespec.tv_sec) / 86400)
}
base.cada("SELECT musica, vector FROM assinaturas ORDER BY modelo LIKE '%/15x%'") { s in   // a fina fica
    if let i = indice[texto(s, 0)], let v = vector(s, 1) { M[i].vec = v }
}
base.cada("SELECT musica, quando FROM audicoes ORDER BY quando") { s in
    if let i = indice[texto(s, 0)], let d = diaDoTexto(texto(s, 1)) { M[i].audicoes.append(d) }
}
var fimDoHistorico = 0.0
base.cada("""
    SELECT x.musica, h.dia, SUM(h.n) FROM historico_apple h JOIN historico_apple_faixas x ON x.faixa = h.faixa
    WHERE h.exportacao = (SELECT MAX(exportacao) FROM historico_apple) AND x.musica IS NOT NULL
      AND h.fim = 'NATURAL_END_OF_TRACK' GROUP BY 1, 2
    """) { s in
    if let i = indice[texto(s, 0)], let d = diaDoTexto(texto(s, 1)) {
        M[i].antigas.append((d, sqlite3_column_double(s, 2))); fimDoHistorico = max(fimDoHistorico, d)
    }
}
// Da biblioteca do Música, as que não têm ficheiro; do catálogo, as que não se têm.
struct Descoberta { let artista: String, titulo: String, album: String, endereco: String, vec: [Float] }
var catalogo: [Descoberta] = []
if let mapa = Base(pasta + "/.mapa-do-catalogo.sqlite") {
    mapa.cada("""
        SELECT f.pid, f.musica, f.artista, f.titulo, f.album, f.endereco, f.genero, a.vector FROM faixas f
        JOIN assinaturas a ON a.faixa = f.id AND a.modelo LIKE '%@-18LUFS'
        WHERE f.indisponivel_em IS NULL AND f.esquecida_em IS NULL AND COALESCE(f.falhas, 0) < 2
        """) { s in
        guard let v = vector(s, 7) else { return }
        let pid = texto(s, 0)
        if pid.isEmpty {
            catalogo.append(Descoberta(artista: texto(s, 2), titulo: texto(s, 3), album: texto(s, 4), endereco: texto(s, 5), vec: v))
        } else if let i = indice[texto(s, 1)] {
            doPid[pid.uppercased()] = i
            if M[i].linha.isEmpty { M[i].linha = "musica:" + pid.uppercased(); M[i].vec = v; M[i].genero = texto(s, 6) }
        }
    }
}
func daLinha(_ l: String) -> Int? {
    l.lowercased().hasPrefix("musica:") ? doPid[String(l.dropFirst(7).prefix(16)).uppercased()] : doCaminho[l.precomposedStringWithCanonicalMapping]
}

// MARK: - As listas, a memória e os gestos

var nomes: [String] = [], listas: [Set<Int>] = []
let pastaDasListas = URL(filePath: pasta).appending(path: "Listas")
for f in ((try? FileManager.default.contentsOfDirectory(at: pastaDasListas, includingPropertiesForKeys: nil)) ?? [])
    .filter({ $0.pathExtension.lowercased() == "m3u8" }).sorted(by: { $0.path < $1.path }) {
    guard let t = try? String(contentsOf: f, encoding: .utf8) else { continue }
    let faixas = Set(t.split(whereSeparator: \.isNewline).filter { !$0.hasPrefix("#") }.compactMap { daLinha(String($0)) })
    if faixas.isEmpty { continue }
    for i in faixas { M[i].listas.append(listas.count) }
    nomes.append(f.deletingPathExtension().lastPathComponent.precomposedStringWithCanonicalMapping); listas.append(faixas)
}

// Uma M3U8 não diz quando cada faixa lá entrou. O génio passa a apontá-lo: as
// que já lá estavam da primeira vez ficam com 0 (não se sabe).
let ficheiroDasEntradas = minha.appending(path: "listas.json")
let entradasDeAntes = lerJSON(ficheiroDasEntradas, [String: [String: Double]].self)
var entradas: [String: [String: Double]] = [:]
for (k, nome) in nomes.enumerated() {
    var e: [String: Double] = [:]
    for i in listas[k] { e[M[i].id] = entradasDeAntes?[nome]?[M[i].id] ?? (entradasDeAntes == nil ? 0 : hoje.rounded(.down)) }
    entradas[nome] = e
}

// memoria.jsonl, escrito pelo tocaTintas: uma linha por gesto.
struct Gesto: Decodable { let quando: String, gesto: String, faixa: String; let lista: String?, parte: Double? }
var gestos: [Gesto] = []
if let t = try? String(contentsOf: minha.appending(path: "memoria.jsonl"), encoding: .utf8) {
    gestos = t.split(separator: "\n").compactMap { try? JSONDecoder().decode(Gesto.self, from: Data($0.utf8)) }
}
var naLista: [(lista: Int, musica: Int, dia: Double)] = []   // audições dentro de uma lista
let primeiroGesto = gestos.first(where: { $0.gesto == "tocou" }).flatMap { diaDoTexto($0.quando) } ?? .infinity
for g in gestos {
    guard let i = daLinha(g.faixa), let d = diaDoTexto(g.quando) else { continue }
    let peso = exp(-(hoje - d) / 180)
    switch g.gesto {
    case "tocou":    if let l = g.lista, let k = nomes.firstIndex(of: l.precomposedStringWithCanonicalMapping) { naLista.append((k, i, d)) }
    case "saltou":   M[i].gesto -= peso * max(0, 1 - 1.5 * (g.parte ?? 0.5))   // saltada a dois terços já não é recusa
    case "desmarcou": M[i].gesto -= peso
    case "marcou", "subiu": M[i].gesto += peso
    case "desceu":   M[i].gesto -= 0.5 * peso
    default: break
    }
}
if let e = lerJSON(dados.appending(path: "estacoes.json"), [String: [String: [String]]].self) {   // sem data: metade
    for (_, g) in e {
        for c in g["promovidas"] ?? [] { if let i = daLinha(c) { M[i].gesto += 0.5 } }
        for c in g["rejeitadas"] ?? [] { if let i = daLinha(c) { M[i].gesto -= 0.5 } }
    }
}
// Antes de haver memória, adivinha-se a lista: seis ou mais faixas seguidas, de
// pelo menos quatro álbuns, que caibam todas na mesma (na mais pequena).
do {
    let todas = M.indices.flatMap { i in M[i].audicoes.map { (i, $0) } }.filter { $0.1 < primeiroGesto }.sorted { $0.1 < $1.1 }
    var i = 0
    while i < todas.count {
        var c = M[todas[i].0].listas, j = i
        while !c.isEmpty, j + 1 < todas.count, todas[j + 1].1 - todas[j].1 < 15.0 / 1440 {
            let d = c.filter { listas[$0].contains(todas[j + 1].0) }
            if d.isEmpty { break }
            c = d; j += 1
        }
        if j - i >= 5, Set(todas[i...j].map { M[$0.0].album }).count >= 4, let k = c.min(by: { listas[$0].count < listas[$1].count }) {
            for x in i...j { naLista.append((k, todas[x].0, todas[x].1)) }
            i = j
        }
        i += 1
    }
}

// Que músicas vêm nas lições: índice → (lição, disco).
nonisolated(unsafe) var nasLicoes: [Int: [(Int, Int)]] = [:]
do {
    var doArtista: [String: [(String, Int, Int)]] = [:]
    for (l, x) in licoes.enumerated() { for (d, y) in x.discos.enumerated() { doArtista[simples(y.artista), default: []].append((simples(y.album), l, d)) } }
    if !doArtista.isEmpty {
        for i in M.indices where !M[i].linha.isEmpty {
            guard let ds = doArtista[simples(M[i].artista)] else { continue }
            let a = simples(M[i].album)
            for (b, l, d) in ds where a == b || (b.count > 4 && a.hasPrefix(b)) { nasLicoes[i, default: []].append((l, d)) }
        }
    }
}

// MARK: - As medidas

// O «vectorizar medir» mede a mistura de cada música. As que dependem da
// gravação (brilho, graves, ruído) dizem mais da fita e do microfone do que de
// quem toca: servem para o retrato, com aviso, e não para comparar leituras.
struct Medidas { var tempo = 0.0, pulso = 0.0, rubato = 0.0, ataques = 0.0, tom = 0, menor = false, clareza = 0.0, dinamica = 0.0, brilho = 0.0, grave = 0.0, aspereza = 0.0 }
nonisolated(unsafe) var medidas: [Int: Medidas] = [:]
nonisolated(unsafe) var impressao: [Int: [UInt32]] = [:]
base.cada("SELECT name FROM sqlite_master WHERE name = 'medidas'") { _ in
    base.cada("SELECT musica, tempo, pulso, rubato, ataques, tom, menor, clareza, dinamica, brilho, grave, aspereza FROM medidas WHERE tempo IS NOT NULL") { s in
        guard let i = indice[texto(s, 0)] else { return }
        func d(_ c: Int32) -> Double { sqlite3_column_double(s, c) }
        medidas[i] = Medidas(tempo: d(1), pulso: d(2), rubato: d(3), ataques: d(4), tom: Int(d(5)), menor: d(6) > 0, clareza: d(7), dinamica: d(8), brilho: d(9), grave: d(10), aspereza: d(11))
    }
}
// As impressões e as notas segundo a segundo pesam muito: lêem-se só as precisas.
nonisolated(unsafe) var cromas: [Int: [Float]] = [:]
// As faixas do Música ouvidas pelo tocaTintas enquanto tocavam (ver ZPOuvidoDoMusica
// no ZPPrincipal.m): um ficheiro por faixa, 12 bytes por segundo.
let pastaDasOuvidas = minha.appending(path: "ouvidas")
// O nome é o persistent ID ou, nas do catálogo fora da biblioteca, o resumo que
// a aplicação faz do artista, do álbum e do título (ZPNomeDasNotas).
let ouvidasDoMusica: [Int: URL] = {
    var porNome: [String: URL] = [:], r: [Int: URL] = [:]
    for u in (try? FileManager.default.contentsOfDirectory(at: pastaDasOuvidas, includingPropertiesForKeys: nil)) ?? [] where u.pathExtension == "notas" { porNome[u.deletingPathExtension().lastPathComponent] = u }
    if porNome.isEmpty { return r }
    for (pid, i) in doPid { if let u = porNome[pid] { r[i] = u } }
    base.cada("SELECT pid, musica, artista, album, titulo FROM faixas_musica WHERE musica IS NOT NULL") { s in
        guard let i = indice[texto(s, 1)], r[i] == nil else { return }
        let t = "\(texto(s, 2))\n\(texto(s, 3))\n\(texto(s, 4))".precomposedStringWithCanonicalMapping.lowercased()
        let resumo = "catalogo-" + Insecure.SHA1.hash(data: Data(t.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        if let u = porNome[texto(s, 0).uppercased()] ?? porNome[resumo] { r[i] = u }
    }
    return r
}()
func lerImpressoes(_ quais: Set<Int>) {
    for i in quais where cromas[i] == nil && ouvidasDoMusica[i] != nil {
        if let d = try? Data(contentsOf: ouvidasDoMusica[i]!), d.count % 12 == 0 { cromas[i] = d.map { Float($0) } }
    }
    let quais = quais.filter { impressao[$0] == nil || cromas[$0] == nil }
    if quais.isEmpty { return }
    base.cada("SELECT musica, cromas FROM medidas WHERE cromas IS NOT NULL") { s in
        guard let i = indice[texto(s, 0)], quais.contains(i), let p = sqlite3_column_blob(s, 1) else { return }
        cromas[i] = UnsafeRawBufferPointer(start: p, count: Int(sqlite3_column_bytes(s, 1))).map { Float($0) }
    }
    base.cada("SELECT musica, impressao FROM impressoes") { s in
        guard let i = indice[texto(s, 0)], quais.contains(i), let p = sqlite3_column_blob(s, 1) else { return }
        var crua: UnsafeMutablePointer<UInt32>?, n: Int32 = 0, algoritmo: Int32 = 0
        if chromaprint_decode_fingerprint(p.assumingMemoryBound(to: CChar.self), sqlite3_column_bytes(s, 1), &crua, &n, &algoritmo, 0) == 1, let crua {
            impressao[i] = Array(UnsafeBufferPointer(start: crua, count: Int(n))); chromaprint_dealloc(crua)
        }
    }
}
// 0 = a mesma gravação; até 0,15 é a mesma, noutra edição ou masterização.
func diferenca(_ a: [UInt32], _ b: [UInt32]) -> Double {
    var melhor = 1.0
    for d in -242...242 {
        let de = max(0, -d), ate = min(a.count, b.count - d)
        if ate - de < 242 { continue }
        var bits = 0
        for i in de..<ate { bits += (a[i] ^ b[i + d]).nonzeroBitCount }
        melhor = min(melhor, Double(bits) / Double(32 * (ate - de)))
    }
    return melhor
}
func mesmaGravacao(_ a: Int, _ b: Int) -> Bool {
    if let x = impressao[a], let y = impressao[b], x.count > 250, y.count > 250 { return diferenca(x, y) <= 0.15 }
    guard let x = M[a].vec, let y = M[b].vec else { return false }   // sem impressões: quase o mesmo som e a mesma duração
    return vDSP.dot(x, y) > 0.985 && abs(M[a].duracao - M[b].duracao) < 3
}
// A mesma melodia? Alinham-se as notas das duas, segundo a segundo, nos doze
// tons (alinhamento temporal elástico): noutro tom e noutro andamento a canção
// reconhece-se na mesma. Devolve a semelhança média do caminho e os meios-tons.
func melodia(_ a: Int, _ b: Int) -> (Double, Int)? {
    func norma(_ c: [Float]) -> [Float] {   // sem a média da faixa: fica o que muda
        let n = c.count / 12
        var media = [Float](repeating: 0, count: 12), r = c
        for t in 0..<n { for k in 0..<12 { media[k] += c[t * 12 + k] / Float(n) } }
        for t in 0..<n {
            var q: Float = 0
            for k in 0..<12 { r[t * 12 + k] -= media[k]; q += r[t * 12 + k] * r[t * 12 + k] }
            q = max(q.squareRoot(), 1e-3)
            for k in 0..<12 { r[t * 12 + k] /= q }
        }
        return r
    }
    guard let x = cromas[a], let y = cromas[b], x.count >= 240, y.count >= 240 else { return nil }
    let A = norma(x), B = norma(y), n = A.count / 12, m = B.count / 12
    var melhor = (-1.0, 0)
    for tom in 0..<12 {
        var antes = [Float](repeating: -.infinity, count: m + 1), passos = [Float](repeating: 0, count: m + 1)
        antes[0] = 0
        for i in 0..<n {
            var actual = [Float](repeating: -.infinity, count: m + 1), p2 = [Float](repeating: 0, count: m + 1)
            let centro = i * m / n, folga = max(m / 5, abs(n - m) + 8)
            for j in max(0, centro - folga)..<min(m, centro + folga) {
                var c: Float = 0
                for k in 0..<12 { c += A[i * 12 + k] * B[j * 12 + (k + tom) % 12] }
                var (v, p) = (antes[j], passos[j])   // em diagonal, ou parando numa delas (a custo)
                if antes[j + 1] - 0.25 > v { v = antes[j + 1] - 0.25; p = passos[j + 1] }
                if actual[j] - 0.25 > v { v = actual[j] - 0.25; p = p2[j] }
                actual[j + 1] = v + c; p2[j + 1] = p + 1
            }
            antes = actual; passos = p2
        }
        let v = Double(antes[m] / max(passos[m], 1))
        if v > melhor.0 { melhor = (v, tom > 6 ? tom - 12 : tom) }
    }
    return melhor
}

// MARK: - O gosto

// O que conta em cada música, vista de um certo dia: as audições pesadas pelo
// tempo que ela cá está (cinco num dia não são cinco em dez anos), há quanto se
// ouviu, e as listas em que está, pesadas pelo uso que se dá a cada uma.
let kSinais = ["audições", "audições por tempo de casa", "último mês", "últimos seis meses", "últimos três anos",
               "há quanto tempo", "tempo de casa", "listas que ouves", "ouvida dentro das listas"]
func sinais(_ T: Double) -> (X: [[Double]], serve: [Bool]) {
    var uso = [Double](repeating: 0, count: listas.count), dentro = [Double](repeating: 0, count: M.count)
    for a in naLista where a.dia < T { uso[a.lista] += 1; dentro[a.musica] += 1 }
    var X = [[Double]](), serve = [Bool]()
    for (i, m) in M.enumerated() {
        let antes = m.antigas.filter { $0.0 < T } + m.audicoes.filter { $0 < T && $0 > fimDoHistorico }.map { ($0, 1.0) }
        let chegou = min(m.chegada, antes.map(\.0).min() ?? .infinity)
        let casa = chegou.isFinite ? max(T - chegou, 1) : 3650
        let n = max(m.total - Double(m.audicoes.filter { $0 >= T }.count), 0)
        func recente(_ t: Double) -> Double { log1p(antes.reduce(0) { $0 + $1.1 * exp(-(T - $1.0) / t) }) }
        let lista = m.listas.map { log1p(uso[$0]) - 0.5 * log(Double(listas[$0].count)) }.max() ?? -4
        X.append([log1p(n), log((n + 1) / (casa + 90)), recente(30), recente(180), recente(1000),
                  log((antes.map { T - $0.0 }.min() ?? 4000) + 1), log(casa), lista, log1p(dentro[i])])
        serve.append(!m.linha.isEmpty && !(chegou.isFinite && chegou >= T))
    }
    return (X, serve)
}
struct Gosto {
    var media = [Double](), desvio = [Double](), w = [Double]()
    func nota(_ x: [Double]) -> Double {
        var s = w[x.count]
        for j in x.indices { s += w[j] * (x[j] - media[j]) / desvio[j] }
        return s
    }
}
// Regressão logística, pelo método de Newton.
func aprender(_ X: [[Double]], _ y: [Bool]) -> Gosto {
    let d = X[0].count, n = Double(X.count)
    var g = Gosto()
    g.media = (0..<d).map { j in X.reduce(0) { $0 + $1[j] } / n }
    g.desvio = (0..<d).map { j in (X.reduce(0) { $0 + pow($1[j] - g.media[j], 2) } / n).squareRoot() + 1e-9 }
    let c = d + 1
    var Z = [Double](); Z.reserveCapacity(X.count * c)
    for x in X { for j in 0..<d { Z.append((x[j] - g.media[j]) / g.desvio[j]) }; Z.append(1) }
    g.w = [Double](repeating: 0, count: c)
    for _ in 0..<12 {
        var h = [Double](repeating: 0, count: c * (c + 1))
        Z.withUnsafeBufferPointer { z in
            for l in 0..<X.count {
                let o = l * c
                var t = 0.0
                for a in 0..<c { t += z[o + a] * g.w[a] }
                let p = 1 / (1 + exp(-t)), q = p * (1 - p), e = p - (y[l] ? 1 : 0)
                for a in 0..<c {
                    let za = z[o + a] * q
                    for b in 0..<c { h[a * (c + 1) + b] += za * z[o + b] }
                    h[a * (c + 1) + c] += e * z[o + a]
                }
            }
        }
        var H = (0..<c).map { Array(h[($0 * (c + 1))..<(($0 + 1) * (c + 1))]) }
        for a in 0...d { H[a][a] += 1; H[a][d + 1] += g.w[a] }
        for a in 0...d {   // Gauss; a matriz é definida positiva
            let p = H[a][a]
            for c in a...(d + 1) { H[a][c] /= p }
            for b in 0...d where b != a { let f = H[b][a]; if f != 0 { for c in a...(d + 1) { H[b][c] -= f * H[a][c] } } }
        }
        for a in 0...d { g.w[a] -= H[a][d + 1] }
    }
    return g
}
func janela(_ T: Double, _ ate: Double) -> (X: [[Double]], y: [Bool]) {
    let (X, serve) = sinais(T)
    let k = M.indices.filter { serve[$0] }
    return (k.map { X[$0] }, k.map { i in M[i].audicoes.contains { $0 >= T && $0 < ate } })
}
func areaSobACurva(_ s: [Double], _ y: [Bool]) -> Double {
    let o = s.indices.sorted { s[$0] < s[$1] }
    var soma = 0.0, p = 0.0
    for (r, i) in o.enumerated() where y[i] { soma += Double(r); p += 1 }
    return (soma - p * (p - 1) / 2) / (p * (Double(y.count) - p))
}

let com = M.filter { !$0.linha.isEmpty }.count
print("genio: \(com) músicas que se podem tocar, \(catalogo.count) do catálogo, \(listas.count) listas, \(naLista.count) audições dentro de listas, \(gestos.count) gestos na memória")
if args[1] == "provar" {
    let a = janela(hoje - 42, hoje - 21), b = janela(hoje - 21, hoje + 1), g = aprender(a.X, a.y)
    for (j, n) in kSinais.enumerated() {
        let s = areaSobACurva(b.X.map { $0[j] }, b.y)
        print("  \(n): sozinho \(String(format: "%.3f", max(s, 1 - s))), peso \(String(format: "%+.2f", g.w[j]))")
    }
    let s = b.X.map(g.nota), o = s.indices.sorted { s[$0] > s[$1] }.prefix(500)
    print(String(format: "  tudo junto: %.3f (0,5 é o acaso); das 500 primeiras, %.0f%% ouviram-se em três semanas, contra %.0f%% ao acaso",
                 areaSobACurva(s, b.y), 100 * Double(o.filter { b.y[$0] }.count) / 500, 100 * Double(b.y.filter { $0 }.count) / Double(b.y.count)))
    if !nasLicoes.isEmpty {   // a crítica ajuda a adivinhar?
        let (_, serve) = sinais(hoje - 21), k = M.indices.filter { serve[$0] }
        for p in [0.15, 0.5, 1.0] {
            print(String(format: "  com a crítica a pesar %.2f: %.3f", p, areaSobACurva(zip(k, s).map { $1 + (nasLicoes[$0] == nil ? 0 : p) }, b.y)))
        }
    }
    exit(0)
}

// MARK: - O retrato

// Em que é que um conjunto de músicas se afasta de outro. Para cada medida, a
// probabilidade de uma música do primeiro, tirada à sorte, a ter maior do que
// uma do segundo: 0,5 é igual, 0,7 já se ouve.
struct Traco { let nome: String, mais: String, menos: String, gravacao: Bool; let de: (Medidas) -> Double? }
let kTracos: [Traco] = [
    Traco(nome: "pulso", mais: "pulso mais marcado", menos: "pulso menos marcado", gravacao: false) { $0.pulso },
    Traco(nome: "rubato", mais: "tempo mais livre", menos: "tempo mais certo", gravacao: false) { $0.rubato },
    Traco(nome: "notas por segundo", mais: "mais notas por segundo", menos: "menos notas por segundo", gravacao: false) { $0.ataques },
    Traco(nome: "modo menor", mais: "mais vezes em modo menor", menos: "mais vezes em modo maior", gravacao: false) { $0.clareza > 0.03 ? ($0.menor ? 1 : 0) : nil },
    Traco(nome: "clareza do tom", mais: "tom mais claro", menos: "tom menos claro", gravacao: false) { $0.clareza },
    Traco(nome: "dinâmica", mais: "mais distância entre o piano e o forte", menos: "volume mais constante", gravacao: true) { $0.dinamica },
    Traco(nome: "brilho", mais: "som mais claro", menos: "som mais escuro", gravacao: true) { $0.brilho },
    Traco(nome: "graves", mais: "mais graves", menos: "menos graves", gravacao: true) { $0.grave },
    Traco(nome: "ruído", mais: "som mais áspero", menos: "som mais limpo", gravacao: true) { $0.aspereza }]
func probabilidade(_ a: [Double], _ b: [Double]) -> Double {
    guard !a.isEmpty, !b.isEmpty else { return 0.5 }
    let o = b.sorted()
    func quantos(_ x: Double, _ igual: Bool) -> Int { var e = 0, d = o.count; while e < d { let m = (e + d) / 2; if o[m] < x || (igual && o[m] == x) { e = m + 1 } else { d = m } }; return e }
    return a.reduce(0) { $0 + Double(quantos($1, false) + quantos($1, true)) / 2 } / Double(a.count * b.count)
}
func afastamentos(_ a: [Int], _ b: [Int]) -> [(traco: Traco, p: Double)] {
    let x = a.compactMap { medidas[$0] }, y = b.compactMap { medidas[$0] }
    guard x.count >= 8, y.count >= 50 else { return [] }
    return kTracos.map { t in (t, probabilidade(x.compactMap(t.de), y.compactMap(t.de))) }.sorted { abs($0.1 - 0.5) > abs($1.1 - 0.5) }
}
func enumerar(_ v: [String]) -> String { v.count < 2 ? v.joined() : v.dropLast().joined(separator: ", ") + " e " + v.last! }
func virgula(_ x: Double, _ casas: Int) -> String { String(format: "%.\(casas)f", x).replacingOccurrences(of: ".", with: ",") }

if args[1] == "retrato" {
    let g = opcaoDeTexto("--genero"), a = opcaoDeTexto("--artista"), l = opcaoDeTexto("--lista")
    var dentro: Set<Int> = []
    if let g { dentro = Set(medidas.keys.filter { simples(M[$0].genero) == simples(g) }) }
    if let a { dentro = Set(medidas.keys.filter { simples(M[$0].artista).hasPrefix(simples(a)) }) }
    if let l, let k = nomes.firstIndex(where: { simples($0) == simples(l) }) { dentro = listas[k].filter { medidas[$0] != nil } }
    guard dentro.count >= 8 else { aviso("genio: só há \(dentro.count) músicas medidas para esse retrato"); exit(1) }
    let resto = medidas.keys.filter { !dentro.contains($0) }
    print("\n\(g ?? a ?? l ?? ""): \(dentro.count) músicas contra \(resto.count) do resto da fonoteca (\(medidas.count) medidas ao todo)\n")
    func mediana(_ v: [Double]) -> Double { v.isEmpty ? 0 : v.sorted()[v.count / 2] }
    let af = afastamentos(Array(dentro), Array(resto))
    for (t, p) in af {
        let x = dentro.compactMap { t.de(medidas[$0]!) }, y = resto.compactMap { t.de(medidas[$0]!) }, c = t.nome == "brilho" ? 0 : 2
        let m = t.nome == "modo menor" ? "\(Int(100 * x.reduce(0, +) / Double(max(x.count, 1)))) % contra \(Int(100 * y.reduce(0, +) / Double(max(y.count, 1)))) %" : "\(virgula(mediana(x), c)) contra \(virgula(mediana(y), c))"
        print("  \(virgula(p, 2))  \(p > 0.5 ? t.mais : t.menos): \(m)\(t.gravacao ? "  (depende também da gravação)" : "")")
    }
    // As mais e as menos típicas: a distância ao centro do conjunto, só no que é da música.
    let ts = af.filter { !$0.traco.gravacao && $0.traco.nome != "modo menor" }.map(\.traco)
    let escala = ts.map { t -> (Double, Double) in
        let x = dentro.compactMap { t.de(medidas[$0]!) }, m = mediana(x)
        return (m, max(mediana(x.map { abs($0 - m) }), 1e-6))
    }
    func longe(_ i: Int) -> Double { zip(ts, escala).reduce(0) { let v = $1.0.de(medidas[i]!) ?? $1.1.0; return $0 + min(abs(v - $1.1.0) / $1.1.1, 6) } }
    let o = dentro.sorted { longe($0) < longe($1) }
    print("\n  As mais típicas:"); for i in o.prefix(5) { print("    \(M[i].artista) — \(M[i].titulo)") }
    print("  As que mais fogem:"); for i in o.suffix(5).reversed() { print("    \(M[i].artista) — \(M[i].titulo)") }
    exit(0)
}

// MARK: - As comparações

// Várias leituras da mesma canção, lado a lado. O título só dá os candidatos;
// quem decide são os dados: a impressão junta as que são a mesma gravação
// noutra edição, e a melodia alinhada confirma que é a mesma canção (ao acaso,
// 97 % dos pares de músicas ficam abaixo de 0,27; versões da mesma, 0,35 a 0,8).
let kMesmaCancao = 0.34
struct Leitura { var i: Int, ano: Int?, colectanea: Bool, meiosTons: Int, certeza: Double }
struct Comparacao { let leituras: [Leitura], mesmaVoz: Bool, valor: Double }
nonisolated(unsafe) var anos: [Int: Int?] = [:]
func anoDaEdicao(_ i: Int) -> Int? {   // ORIGINALDATE, DATE, ou um ano no nome do álbum, se for mais antigo
    if let a = anos[i] { return a }
    var a: Int? = nil
    if let f = FileHandle(forReadingAtPath: M[i].linha), let d = try? f.read(upToCount: 1 << 18), d.prefix(4) == Data("fLaC".utf8) {
        for e in ["ORIGINALDATE=", "DATE="] where a == nil {
            var de = d.startIndex
            while a == nil, let r = d.range(of: Data(e.utf8), in: de..<d.endIndex) {
                de = r.upperBound
                if e == "DATE=", r.lowerBound > d.startIndex, d[r.lowerBound - 1] > 64 { continue }   // é o fim de ORIGINALDATE
                a = Int(String(decoding: d[r.upperBound..<min(r.upperBound + 4, d.endIndex)], as: UTF8.self))
            }
        }
    }
    if let m = M[i].album.firstMatch(of: #/\b(19\d\d|20\d\d)\b/#), let n = Int(m.1), n < a ?? 9999 { a = n }
    anos[i] = a
    return a
}
func comparar(_ quais: [Int]) -> Comparacao? {
    // As mesmas gravações primeiro: de cada uma fica a edição mais antiga, que
    // é a que diz de quando é.
    var gravacoes: [[Int]] = []
    for i in quais.sorted(by: { (anoDaEdicao($0) ?? 9999, M[$1].total) < (anoDaEdicao($1) ?? 9999, M[$0].total) }) {
        if let k = gravacoes.firstIndex(where: { g in
            if mesmaGravacao(g[0], i) { return true }
            guard let (v, t) = melodia(g[0], i) else { return false }
            let r = M[i].duracao / max(M[g[0]].duracao, 1)
            // A mesma numa cópia muito diferente, ou com a fita a outra velocidade.
            return (v > 0.58 && t == 0 && abs(M[i].duracao - M[g[0]].duracao) < 4) || (v > 0.5 && abs(t) == 1 && abs(r - pow(2, Double(t) / -12)) < 0.012)
        }) { gravacoes[k].append(i) } else { gravacoes.append([i]) }
    }
    guard gravacoes.count >= 2 else { return nil }
    // A que mais se parece com as outras serve de referência.
    let ds = gravacoes.map { $0[0] }
    var melhor: (Int, [(Double, Int)]) = (0, [])
    for a in ds.indices.prefix(8) {
        let m = ds.indices.map { b in a == b ? (1.0, 0) : melodia(ds[a], ds[b]) ?? (0, 0) }
        if m.filter({ $0.0 >= kMesmaCancao }).count > melhor.1.filter({ $0.0 >= kMesmaCancao }).count { melhor = (a, m) }
    }
    let r = ds.indices.filter { melhor.1[$0].0 >= kMesmaCancao }
    guard r.count >= 2 else { return nil }
    var ls = r.map { Leitura(i: ds[$0], ano: anoDaEdicao(ds[$0]), colectanea: false, meiosTons: melhor.1[$0].1, certeza: melhor.1[$0].0) }
    // Entre vozes diferentes, um título de uma palavra só ou de género («Flower»,
    // «Variações em ré menor») repete-se por acaso: aí a melodia tem de ser mais clara.
    if Set(ls.map { simples(M[$0.i].artista) }).count > 1 {
        let t = M[ls[0].i].titulo.replacingOccurrences(of: "\\s*[\\(\\[].*$", with: "", options: .regularExpression)
        if t.split(separator: " ").count < 2 || simples(t).hasPrefix("variacoes") || simples(t).hasPrefix("fadocorrido") || simples(t).hasPrefix("fadomenor") { ls.removeAll { $0.certeza < 0.40 } }
        guard ls.count >= 2 else { return nil }
    }
    // Um ensaio ou uma conversa de doze minutos não é uma leitura.
    let meio = ls.map { M[$0.i].duracao }.sorted()[(ls.count - 1) / 2]
    ls.removeAll { M[$0.i].duracao > 1.9 * meio }
    guard ls.count >= 2 else { return nil }
    // Os tons dão a volta à oitava: corta-se no intervalo maior, para ficarem o mais juntos possível.
    do {
        let t = Set(ls.map { ($0.meiosTons + 24) % 12 }).sorted()
        if let k = t.indices.max(by: { (t[($0 + 1) % t.count] - t[$0] + 12) % 12 < (t[($1 + 1) % t.count] - t[$1] + 12) % 12 }), t.count > 1 {
            let base = t[(k + 1) % t.count]
            for x in ls.indices { ls[x].meiosTons = ((ls[x].meiosTons + 24) % 12 - base + 12) % 12 }
        } else { for x in ls.indices { ls[x].meiosTons = 0 } }
    }
    let mesmaVoz = Set(ls.map { simples(M[$0.i].artista) }).count == 1
    if ls.count > 6 {   // as que mais diferem entre si
        var ficam = [ls[0]]
        while ficam.count < 6, let x = ls.filter({ l in !ficam.contains { $0.i == l.i } }).min(by: { a, b in
            func perto(_ l: Leitura) -> Float { ficam.map { vDSP.dot(M[$0.i].vec!, M[l.i].vec!) }.max()! }
            return perto(a) < perto(b) }) { ficam.append(x) }
        ls = ficam
    }
    ls.sort { ($0.ano ?? 9999) < ($1.ano ?? 9999) }
    var afastam: Float = 0
    for a in ls { for b in ls { afastam = max(afastam, 1 - vDSP.dot(M[a.i].vec!, M[b.i].vec!)) } }
    let queridas = ls.map { log1p(M[$0.i].total) }.max()!
    return Comparacao(leituras: ls, mesmaVoz: mesmaVoz, valor: queridas + 4 * Double(afastam) + 0.4 * Double(ls.count) + Double(ls.compactMap { abs($0.meiosTons) }.max() ?? 0) * 0.2)
}
func comparacoes(_ servem: [Int]) -> [Comparacao] {
    var porTitulo: [String: [Int]] = [:]
    for i in servem where medidas[i] != nil && M[i].vec != nil {
        let t = chaveDoTitulo(M[i].titulo)
        if t.count >= 4 { porTitulo[t, default: []].append(i) }
    }
    let grupos = porTitulo.values.filter { $0.count >= 2 && $0.count <= 24 }
    lerImpressoes(Set(grupos.flatMap { $0 }))
    var todas: [Comparacao?] = []
    let v = grupos.flatMap { g -> [[Int]] in   // a mesma voz ao longo do tempo, ou várias vozes
        let vozes = Dictionary(grouping: g) { simples(M[$0].artista) }
        return vozes.values.filter { $0.count >= 2 } + (vozes.count >= 2 ? [vozes.values.map { $0.max { M[$0].total < M[$1].total }! }] : [])
    }
    for g in v { for i in g { _ = anoDaEdicao(i) } }
    todas = [Comparacao?](repeating: nil, count: v.count)
    let fecho = NSLock()
    DispatchQueue.concurrentPerform(iterations: v.count) { k in let c = comparar(v[k]); fecho.withLock { todas[k] = c } }
    return todas.compactMap { $0 }.sorted { $0.valor > $1.valor }
}
// O disco é uma colectânea quando traz gravações que já saíram noutro mais
// antigo: aí o ano da edição não é o da gravação, e não se diz que seja.
func marcarColectaneas(_ cs: [Comparacao]) -> [Comparacao] {
    let discos = Set(cs.flatMap { $0.leituras.map { M[$0.i].album } })
    var antigas: [String: Bool] = [:]
    let porTitulo = Dictionary(grouping: M.indices.filter { !M[$0].linha.isEmpty }) { simples(M[$0].artista) + chaveDoTitulo(M[$0].titulo) }
    let doDisco = Dictionary(grouping: M.indices.filter { !M[$0].linha.isEmpty && discos.contains(M[$0].album) }) { M[$0].album }
    lerImpressoes(Set(doDisco.values.flatMap { $0 }.flatMap { i -> [Int] in   // de uma vez só: é a base de dados toda
        let g = porTitulo[simples(M[i].artista) + chaveDoTitulo(M[i].titulo)] ?? []; return g.count > 1 ? g : [] }))
    for d in discos {
        let dele = doDisco[d] ?? []
        antigas[d] = dele.contains { i in (porTitulo[simples(M[i].artista) + chaveDoTitulo(M[i].titulo)] ?? []).contains { j in
            guard M[j].album != d, let a = anoDaEdicao(i), let b = anoDaEdicao(j) else { return false }
            return b < a - 1 && mesmaGravacao(i, j) } }
        || d.range(of: "best of|essential|collection|anthology|greatest|o melhor|legacy|nossa:|the art of|complete", options: [.regularExpression, .caseInsensitive]) != nil
    }
    return cs.map { c in Comparacao(leituras: c.leituras.map { var l = $0; l.colectanea = antigas[M[l.i].album] ?? false; return l }, mesmaVoz: c.mesmaVoz, valor: c.valor) }
}
// O que se ouve de diferente, só do que se mediu e quando a diferença é grande.
func descrever(_ c: Comparacao, _ quantos: Int = 3) -> String { diferencasDe(c, quantos).0 }
func diferencasDe(_ c: Comparacao, _ quantos: Int) -> (String, Int) {
    let ls = c.leituras, numero = ["", "", "duas", "três", "quatro", "cinco", "seis"][ls.count]
    let titulo = M[ls[0].i].titulo.replacingOccurrences(of: "\\s*[\\(\\[].*$", with: "", options: .regularExpression)
    let albuns = Dictionary(grouping: ls) { M[$0.i].album }
    func nome(_ l: Leitura) -> String {
        if !c.mesmaVoz { return M[l.i].artista.replacingOccurrences(of: ", ", with: " / ") }
        // No mesmo disco, distinguem-se pelo título («Frágil (II)»), se não for igual, ou pela duração.
        let doDisco = albuns[M[l.i].album]!, outro = Set(doDisco.map { M[$0.i].titulo }).count == doDisco.count
        let d = doDisco.count < 2 ? "«\(M[l.i].album)»" : outro ? "«\(M[l.i].titulo)» de «\(M[l.i].album)»" : "«\(M[l.i].album)», faixa de \(minutos(M[l.i].duracao))"
        return l.ano.map { l.colectanea ? "\(d) (colectânea de \($0))" : "\(d) (disco de \($0))" } ?? d
    }
    func minutos(_ s: Double) -> String { "\(Int(s.rounded()) / 60) min \(Int(s.rounded()) % 60) s" }
    func porExtenso(_ l: Leitura) -> String { nome(l).contains(minutos(M[l.i].duracao)) ? "" : " (\(minutos(M[l.i].duracao)))" }
    var t = c.mesmaVoz ? "Ouve estas \(numero) versões de «\(titulo)», de \(M[ls[0].i].artista), e repara no que muda."
                       : "«\(titulo)» por \(enumerar(ls.map { M[$0.i].artista.replacingOccurrences(of: ", ", with: " / ") })): a mesma melodia, \(numero) leituras. Falo só destas gravações, não de quem canta."
    var pontos: [(Double, String)] = []
    func extremos(_ f: (Medidas) -> Double) -> (Leitura, Leitura, Double, Double) {
        let o = ls.sorted { f(medidas[$0.i]!) < f(medidas[$1.i]!) }
        return (o.first!, o.last!, f(medidas[o.first!.i]!), f(medidas[o.last!.i]!))
    }
    let baixo = ls.min { $0.meiosTons < $1.meiosTons }!, alto = ls.max { $0.meiosTons < $1.meiosTons }!, n = alto.meiosTons - baixo.meiosTons
    if n >= 1, n <= 7 {
        let q = [1: "meio-tom", 2: "um tom", 3: "um tom e meio", 4: "dois tons", 5: "dois tons e meio", 6: "três tons", 7: "três tons e meio"][n]!
        pontos.append((0.6 + 0.25 * Double(n), "O tom de \(nome(alto)) está \(q) acima do de \(nome(baixo))."))
    }
    let (certa, livre, r0, r1) = extremos { $0.rubato }
    if r1 - r0 > 2, r1 / max(r0, 0.1) > 1.5 { pontos.append((min(r1 / max(r0, 0.1), 4) / 2.5, "O andamento mexe-se mais na gravação de \(nome(livre)) do que na de \(nome(certa)).")) }
    let (vazia, cheia, a0, a1) = extremos { $0.ataques }
    if a1 - a0 > 0.7 { pontos.append(((a1 - a0) / 1.2, "Em \(nome(cheia)) tocam-se \(virgula(a1, 1)) notas por segundo; em \(nome(vazia)), \(virgula(a0, 1)).")) }
    let o = ls.sorted { M[$0.i].duracao < M[$1.i].duracao }, d0 = M[o.first!.i].duracao, d1 = M[o.last!.i].duracao
    if d1 / d0 > 1.15 { pontos.append(((d1 / d0 - 1) * 2, "A mais curta é \(nome(o.first!))\(porExtenso(o.first!)); a mais comprida, \(nome(o.last!))\(porExtenso(o.last!)).")) }
    var pior: (Float, Leitura, Leitura) = (1, ls[0], ls[0])
    for a in ls { for b in ls { let x = vDSP.dot(M[a.i].vec!, M[b.i].vec!); if x < pior.0 { pior = (x, a, b) } } }
    if ls.count > 2, pior.0 < 0.72 { pontos.append((Double(1 - pior.0) * 3, "As que soam mais longe uma da outra, no conjunto da voz, do acompanhamento e da gravação, são \(nome(pior.1)) e \(nome(pior.2)).")) }
    let ditos = pontos.sorted { $0.0 > $1.0 }.prefix(quantos).map(\.1)
    t += ditos.isEmpty ? " São quase iguais no que sei medir: o que as separa tens de ser tu a ouvir." : " " + ditos.joined(separator: " ")
    return (t, pontos.count)
}
if args[1] == "comparar" {
    let t = opcaoDeTexto("--titulo").map(simples), a = opcaoDeTexto("--artista").map(simples)
    let cs = comparacoes(M.indices.filter { !M[$0].linha.isEmpty && (t == nil || simples(M[$0].titulo).hasPrefix(t!)) && (a == nil || simples(M[$0].artista).hasPrefix(a!)) })
    print("\(cs.count) canções com mais do que uma leitura, entre \(medidas.count) músicas medidas")
    for c in marcarColectaneas(Array(cs.prefix(opcao("--faixas", 12)))) {
        print("\n" + descrever(c))
        for l in c.leituras { let m = medidas[l.i]!; print("   \(l.ano.map(String.init) ?? "?")\(l.colectanea ? "*" : " ") \(M[l.i].artista) — \(M[l.i].titulo) · \(M[l.i].album) · \(l.meiosTons) mt, melodia \(virgula(l.certeza, 2)), rubato \(virgula(m.rubato, 1)), \(virgula(m.ataques, 1)) notas/s") }
    }
    exit(0)
}

// MARK: - O cérebro (cerebro.swift)

if ["estudar", "conversar", "lembrar"].contains(args[1]) {
    guard let c = Cerebro(pesado: args[1] != "lembrar" && !mudo) else { aviso("genio: não abri a memória"); exit(1) }
    let fim: Int32
    switch args[1] {
    case "estudar": fim = await c.estudar(minutos: Double(opcao("--minutos", 10)), provar: args.contains("--provar"))
    case "lembrar": fim = args.count > 3 ? c.lembrar(args[3]) : 2
    default: fim = await c.conversar()
    }
    fflush(stdout); _exit(fim)   // sem as despedidas do C++: o Metal do llama.cpp queixa-se se o modelo ainda lá estiver
}

// MARK: - O devaneio

try? FileManager.default.createDirectory(at: minha, withIntermediateDirectories: true)
struct Faixa: Codable { let artista: String, titulo: String, album: String, linha: String }
struct Proposta: Codable { var nome: String, porque: String; let tipo: String, ficheiro: String, criada: String; let faixas: [Faixa], catalogo: [Faixa] }
let ficheiroDasPropostas = minha.appending(path: "propostas.json")
// O que se propôs há menos de dez dias não se repete.
let ficheiroDoPassado = minha.appending(path: "propostas-passadas.json")
var passado = (lerJSON(ficheiroDoPassado, [String: Double].self) ?? [:]).filter { hoje - $0.value < 10 }

let treino = janela(hoje - 21, hoje + 1), gosto = aprender(treino.X, treino.y)
let (X, _) = sinais(hoje)
// As que servem: com som conhecido, entre minuto e meio e doze minutos.
let C = M.indices.filter { !M[$0].linha.isEmpty && M[$0].vec != nil && M[$0].duracao > 90 && M[$0].duracao < 720 && passado[M[$0].id] == nil }
guard C.count > 500 else { aviso("genio: músicas a menos para propor"); exit(1) }
nonisolated(unsafe) var nota = C.map { i -> Double in
    let novas = M[i].listas.map { hoje - (entradas[nomes[$0]]?[M[i].id] ?? 0) }.min() ?? .infinity   // posta há pouco numa lista
    return gosto.nota(X[i]) + (nasLicoes[i] == nil ? 0 : 0.15) + 0.8 * M[i].gesto + 0.6 * exp(-novas / 45)
}
do { let m = vDSP.mean(nota), d = max(vDSP.rootMeanSquare(vDSP.add(-m, nota)), 1e-6); nota = nota.map { min(max(($0 - m) / d, -2.5), 2.5) } }
let nC = C.count
nonisolated(unsafe) var V = [Float]()
V.reserveCapacity(nC * kDim)
for i in C { V += M[i].vec! }
@Sendable func semelhancas(_ v: [Float]) -> [Float] {
    var r = [Float](repeating: 0, count: nC)
    vDSP_mmul(V, 1, v, 1, &r, 1, vDSP_Length(nC), 1, vDSP_Length(kDim))
    return r
}
let titulos = C.map { chaveDoTitulo(M[$0].titulo) }
let artistas = C.map { M[$0].artista.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }
let semOuvir = C.map { hoje - M[$0].ultima }
let nunca = C.map { M[$0].total < 1 }

enum Tipo: String, CaseIterable { case gosto, saudade, estreia, viagem, ousadia }
struct Sequencia { var faixas: [Int], valor: Double, tipo: Tipo }

// MARK: - A Joana por conta própria

// A ousadia é dela: uma aposta em música longe do que o ZP ouve. Cada terreno
// (o género do ficheiro) tem um cadastro, apostas ganhas e perdidas, conforme o
// que ele fez às faixas que ela propôs: tocar até contar é ganhar, saltar ou
// desmarcar é perder. Escolhe por amostragem de Thompson: insiste no que lhe
// correu bem, mas nunca deixa de experimentar o que não conhece, nem pergunta
// ao gosto dele. É aí que ela é independente.
struct Terreno: Codable { var ganhas = 0.0, perdidas = 0.0 }
struct Aposta: Codable { var genero: String, quando: Double, faixas: [String] }
struct Caracter: Codable { var terrenos: [String: Terreno] = [:], apostas: [Aposta] = [] }
let ficheiroDoCaracter = minha.appending(path: "joana.json")
var joana = lerJSON(ficheiroDoCaracter, Caracter.self) ?? Caracter()
do {   // o cadastro refaz-se sempre das apostas e da memória
    joana.terrenos = [:]
    for a in joana.apostas {
        let dela = Set(a.faixas)
        for g in gestos {
            guard let d = diaDoTexto(g.quando), d >= a.quando, d < a.quando + 30, let i = daLinha(g.faixa), dela.contains(M[i].id) else { continue }
            var t = joana.terrenos[a.genero] ?? Terreno()
            if g.gesto == "tocou" { t.ganhas += 1 } else if g.gesto == "desmarcou" || (g.gesto == "saltou" && (g.parte ?? 1) < 0.5) { t.perdidas += 1 }
            joana.terrenos[a.genero] = t
        }
    }
}
// O centro do que ele tem ouvido, e a que distância fica cada música.
let centroDele: [Float] = {
    var c = [Float](repeating: 0, count: kDim)
    for i in M.indices {
        guard let v = M[i].vec else { continue }
        let p = M[i].audicoes.reduce(0) { $0 + exp(-(hoje - $1) / 60) }
        if p > 0 { vDSP.add(c, vDSP.multiply(Float(log1p(p)), v), result: &c) }
    }
    return vDSP.divide(c, max(vDSP.sumOfSquares(c).squareRoot(), 1e-6))
}()
let proximidade = semelhancas(centroDele)
let limiarLonge: Float = { let o = proximidade.sorted(); return o[o.count * 35 / 100] }()
let porTerreno = Dictionary(grouping: (0..<nC).filter { !M[C[$0]].genero.isEmpty }) { M[C[$0]].genero }
var terrenoDaAposta = ""
nonisolated(unsafe) var longe: Set<Int> = []
do {
    // Beta(1 + ganhas, 1 + perdidas), pelo máximo e mínimo de gamas inteiras.
    func gama(_ k: Double) -> Double { (0..<max(1, Int(k.rounded()))).reduce(0) { x, _ in x - log(Double.random(in: 1e-12..<1)) } }
    let recentes = Set(joana.apostas.suffix(3).map(\.genero))
    var melhor = -1.0
    for (g, is_) in porTerreno where !recentes.contains(g) {
        let l = is_.filter { proximidade[$0] < limiarLonge && M[C[$0]].total < 3 }
        guard l.count >= quantas * 3 else { continue }
        let t = joana.terrenos[g] ?? Terreno(), a = gama(1 + t.ganhas), b = gama(1 + t.perdidas)
        if a / (a + b) > melhor { melhor = a / (a + b); terrenoDaAposta = g; longe = Set(l) }
    }
}

func compor(_ tipo: Tipo, _ semente: Int, _ destino: Int, _ sorte: inout SystemRandomNumberGenerator) -> Sequencia? {
    let deA = semelhancas(M[C[semente]].vec!)
    let deB = tipo == .viagem ? semelhancas(M[C[destino]].vec!) : deA
    func cabe(_ i: Int) -> Bool {
        switch tipo {
        case .gosto, .viagem: return true
        case .saudade: return M[C[i]].total >= 5 && semOuvir[i] > 365
        case .estreia: return nunca[i]
        case .ousadia: return longe.contains(i)
        }
    }
    func valorProprio(_ i: Int) -> Double {
        switch tipo {
        case .gosto, .viagem: return nota[i]
        case .saudade: return min(log1p(M[C[i]].total) - 1.5, 2) + 0.5 * M[C[i]].gesto   // gostou-se muito
        case .estreia: return min(0.8 * M[C[i]].gesto, 1)
        case .ousadia: return nasLicoes[C[i]] == nil ? 0 : 1   // aqui manda ela, e ouve a crítica
        }
    }
    let possiveis = (0..<nC).filter { $0 == semente || $0 == destino || cabe($0) }
    let interesse = Dictionary(uniqueKeysWithValues: possiveis.map { ($0, 8 * Double(max(deA[$0], deB[$0])) + 0.5 * valorProprio($0)) })
    let ordenadas = possiveis.sorted { interesse[$0]! > interesse[$1]! }
    var reserva = Array(ordenadas.prefix(220))
    // As nunca ouvidas têm nota baixa por isso mesmo: sem lugar marcado não entravam.
    if tipo == .gosto || tipo == .viagem { reserva += ordenadas.dropFirst(220).filter { nunca[$0] }.prefix(40) }
    guard reserva.count >= quantas * 3 else { return nil }
    let n = reserva.count
    var R = [Float](); for i in reserva { R += V[(i * kDim)..<((i + 1) * kDim)] }
    var Rt = [Float](repeating: 0, count: R.count), S = [Float](repeating: 0, count: n * n)
    vDSP_mtrans(R, 1, &Rt, 1, vDSP_Length(kDim), vDSP_Length(n))
    vDSP_mmul(R, 1, Rt, 1, &S, 1, vDSP_Length(n), vDSP_Length(n), vDSP_Length(kDim))
    let proprio = reserva.map(valorProprio), media = vDSP.mean(S), k = quantas

    func valor(_ s: [Int]) -> Double {
        var v = 0.0, estreias = 0
        for p in 0..<k {
            let a = s[p], i = reserva[a]
            v += 0.6 * proprio[a]
            if nunca[i] { estreias += 1 }
            if tipo == .viagem {   // de A para B, ao compasso
                let f = Double(p) / Double(k - 1)
                v += 6 * ((1 - f) * Double(deA[i]) + f * Double(deB[i]))
            } else { v += 3 * Double(deA[i]) }
            if p > 0 {
                let c = S[s[p - 1] * n + a]
                v += 6 * Double(c - media)
                if c > 0.93 { v -= 2 }   // quase igual não é passagem
            }
            for q in 0..<p {
                let j = reserva[s[q]]
                if artistas[i] == artistas[j] { v -= p - q < 6 ? 3 : 1.2 }
                if titulos[i] == titulos[j] { v -= 6 }
            }
        }
        // A surpresa: um quinto do que ainda nunca se ouviu, para não se fechar no conhecido.
        if tipo == .gosto || tipo == .viagem { v -= 5.0 * Double(max(0, k / 5 - estreias)) }
        return v / Double(k)
    }
    var s = Array((0..<n).shuffled(using: &sorte).prefix(k))
    let a0 = reserva.firstIndex(of: semente)
    if let a0, !s.contains(a0) { s[0] = a0 }
    var actual = valor(s), melhor = s, doMelhor = actual, dentro = Set(s)
    let voltas = 9000
    for t in 0..<voltas {   // arrefecimento simulado: trocar duas, ou trazer outra
        let calor = 0.12 * pow(0.01, Double(t) / Double(voltas))
        var novo = s
        let p = Int.random(in: 0..<k, using: &sorte)
        var entra = -1
        if Bool.random(using: &sorte) { novo.swapAt(p, Int.random(in: 0..<k, using: &sorte)) } else {
            entra = Int.random(in: 0..<n, using: &sorte)
            if dentro.contains(entra) || s[p] == a0 { continue }
            novo[p] = entra
        }
        let v = valor(novo)
        if v > actual || Double.random(in: 0..<1, using: &sorte) < exp((v - actual) / calor) {
            if entra >= 0 { dentro.remove(s[p]); dentro.insert(entra) }
            s = novo; actual = v
            if v > doMelhor { doMelhor = v; melhor = s }
        }
    }
    return Sequencia(faixas: melhor.map { reserva[$0] }, valor: doMelhor, tipo: tipo)
}

// As sementes tiram-se à sorte, com mais bilhetes para as de que se gosta.
let sementesPorTipo = max(4, opcao("--sementes", 12))
var pedidos: [(Tipo, Int, Int)] = []
do {
    let bilhetes = nota.map { exp(1.2 * $0) }
    var acumulado = [Double](), soma = 0.0
    for b in bilhetes { soma += b; acumulado.append(soma) }
    func tirar() -> Int {
        let x = Double.random(in: 0..<soma); var a = 0, b = nC - 1
        while a < b { let m = (a + b) / 2; if acumulado[m] > x { b = m } else { a = m + 1 } }
        return a
    }
    for t in Tipo.allCases { for _ in 0..<sementesPorTipo {
        var a = tirar(), b = tirar()
        if t == .ousadia {
            guard let x = longe.filter({ nasLicoes[C[$0]] != nil }).randomElement() ?? longe.randomElement() else { continue }
            a = Bool.random() ? longe.randomElement()! : x; b = a
        }
        if t == .viagem {   // o destino tem de ser outra terra, mas haver caminho até lá
            for _ in 0..<60 { let c = vDSP.dot(M[C[a]].vec!, M[C[b]].vec!); if c > 0.35 && c < 0.6 && artistas[a] != artistas[b] { break }; b = tirar() }
        }
        pedidos.append((t, a, b))
    } }
}
var compostas = [Sequencia?](repeating: nil, count: pedidos.count)
let fecho = NSLock(), comeco = Date()
DispatchQueue.concurrentPerform(iterations: max(1, par)) { f in
    var sorte = SystemRandomNumberGenerator()
    for x in stride(from: f, to: pedidos.count, by: max(1, par)) {
        let s = compor(pedidos[x].0, pedidos[x].1, pedidos[x].2, &sorte)
        fecho.withLock { compostas[x] = s }
    }
}
// A melhor de cada tipo, sem artistas a mais em comum com as já escolhidas.
var escolhidas: [Sequencia] = []
for t in Tipo.allCases {
    let boas = compostas.compactMap { $0 }.filter { $0.tipo == t }.sorted { $0.valor > $1.valor }
    let usados = Set(escolhidas.flatMap { $0.faixas.map { artistas[$0] } }), jaFaixas = Set(escolhidas.flatMap(\.faixas))
    if let s = boas.first(where: { Set($0.faixas.map { artistas[$0] }).intersection(usados).count <= 4 && jaFaixas.isDisjoint(with: $0.faixas) })
        ?? boas.first(where: { jaFaixas.isDisjoint(with: $0.faixas) }) { escolhidas.append(s) }
}
print(String(format: "genio: %d sequências, %d trocas ensaiadas, em %.0f s", pedidos.count, pedidos.count * 9000, Date().timeIntervalSince(comeco)))

// MARK: - A fala

@Generable struct Fala {
    @Guide(description: "Um nome para a lista, em português de Portugal, de duas a cinco palavras, evocativo, sem aspas, sem géneros e sem nomes de artistas")
    var nome: String
}
func generos(_ s: Sequencia) -> [String] {
    var n: [String: Int] = [:]
    for i in s.faixas where !M[C[i]].genero.isEmpty { n[M[C[i]].genero, default: 0] += 1 }
    return n.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(3).map(\.key)
}
func emPortugues(_ g: String) -> String {
    ["Erudite": "música erudita", "Opera": "ópera", "Electronic": "electrónica", "Electronica": "electrónica", "Portuguesa": "música portuguesa",
     "Brasileira": "música brasileira", "Classical": "música erudita"][g] ?? g
}
// Porque aposta: a que distância está, por onde se liga ao que ele já gosta, e
// como lhe correram as apostas de antes. Tudo contado, nada inventado.
func semOuvirHa(_ i: Int) -> Double { hoje - M[i].ultima }
func ponte(_ s: Sequencia) -> String {
    let abaixo = Double(s.faixas.map { p in proximidade.filter { $0 < proximidade[p] }.count }.reduce(0, +)) / Double(s.faixas.count * nC)
    var t = "Isto não é o que me pedirias: é \(emPortugues(terrenoDaAposta)), e está mais longe do que tens ouvido do que \(Int((100 * (1 - abaixo)).rounded()))% da tua música."
    // Em quê: as medidas que mais o separam do que ele tem ouvido.
    let ouvidas = M.indices.filter { semOuvirHa($0) < 60 }
    let em = afastamentos(s.faixas.map { C[$0] }, ouvidas).filter { !$0.traco.gravacao && abs($0.p - 0.5) > 0.2 }.prefix(2)
    if !em.isEmpty { t += " Tem \(enumerar(em.map { $0.p > 0.5 ? $0.traco.mais : $0.traco.menos }))." }
    // A ponte: o som mais perto do que ele já gosta. A impressão põe de fora a
    // mesma gravação noutro álbum; outra leitura da mesma peça é uma ponte como
    // as outras, e diz-se que o é.
    let queridas = (0..<nC).filter { M[C[$0]].total >= 15 && !longe.contains($0) }
    var candidatas: [(Float, Int, Int)] = []
    for p in s.faixas {
        let x = semelhancas(M[C[p]].vec!)
        for q in queridas.sorted(by: { x[$0] > x[$1] }).prefix(12) { candidatas.append((x[q], p, q)) }
    }
    candidatas.sort { $0.0 > $1.0 }
    lerImpressoes(Set(candidatas.prefix(16).flatMap { [C[$0.1], C[$0.2]] }))
    if let m = candidatas.prefix(16).first(where: { c in   // outro artista e outro título: a si própria não é ponte
        let a = M[C[c.1]], b = M[C[c.2]]
        return simples(a.artista) != simples(b.artista) && chaveDoTitulo(a.titulo) != chaveDoTitulo(b.titulo) && !mesmaGravacao(C[c.1], C[c.2])
    }) {
        let a = M[C[m.1]], b = M[C[m.2]]
        if let (v, _) = melodia(C[m.1], C[m.2]), v >= kMesmaCancao {
            t += " Aposto porque há uma ponte: «\(a.titulo)», por \(a.artista), é outra leitura de uma peça que já ouviste \(Int(b.total)) vezes por \(b.artista)."
        } else {
            t += " Aposto porque há uma ponte: «\(a.titulo)», de \(a.artista), é a que soa mais perto de «\(b.titulo)», de \(b.artista), que já ouviste \(Int(b.total)) vezes."
        }
    }
    if let u = joana.apostas.last, let r = joana.terrenos[u.genero], r.ganhas + r.perdidas > 0 {
        t += r.ganhas > r.perdidas ? " A última aposta, \(emPortugues(u.genero)), correu-me bem." : " A última aposta, \(emPortugues(u.genero)), correu-me mal; insisto noutro lado."
    }
    return t
}
// O que a crítica diz de um disco desta lista, citado à letra. É o código que o
// escreve: posta a falar da crítica, a Joana inventou uma («não concordo com a
// crítica que diz que o μ‐Ziq é apenas um passatempo», 2026-12-31).
func critica(_ s: Sequencia) -> String {
    for p in s.faixas {
        guard let (l, d) = nasLicoes[C[p]]?.first(where: { !licoes[$0.0].discos[$0.1].termos.isEmpty }) else { continue }
        let x = licoes[l].discos[d]
        return " De «\(x.album)», de \(x.artista), a crítica diz «\(x.termos.prefix(3).joined(separator: "», «"))»" + (x.lugar.map { ", e dá-lhe o lugar \($0)" } ?? "") + " em «\(licoes[l].titulo)»."
    }
    return ""
}
func motivo(_ s: Sequencia) -> String {
    let a = M[C[s.faixas.first!]], b = M[C[s.faixas.last!]]
    switch s.tipo {
    case .gosto:   return "Está perto do que tens ouvido, com \(s.faixas.filter { nunca[$0] }.count) que nunca ouviste pelo meio."
    case .saudade: return "Já as ouviste muito, e não as ouves há mais de um ano."
    case .estreia: return "Tem-las e nunca as ouviste; soam ao que te costuma agradar."
    case .ousadia: return ponte(s)
    case .viagem:  return "Começa em \(a.artista) e vai, passo a passo, até \(b.artista)."
    }
}
let nomeDeRecurso: [Tipo: String] = [.gosto: "Ao teu gosto", .saudade: "Saudades", .estreia: "Por estrear", .viagem: "De um lado ao outro", .ousadia: "Confia em mim"]
let modelo = SystemLanguageModel.default
func falar(_ s: Sequencia) async -> (String, String) {
    let recurso = (nomeDeRecurso[s.tipo]!, motivo(s) + critica(s))
    guard !mudo, modelo.isAvailable else { return recurso }
    let artistasDela = Array(NSOrderedSet(array: s.faixas.map { M[C[$0]].artista })) as! [String]
    // O motivo escreve-o o código, que o sabe; ao modelo pede-se o nome e a
    // apresentação. Deixá-lo explicar dava «Ouvir o que já conheces» a uma lista
    // de músicas nunca ouvidas.
    let exemplos: [Tipo: String] = [
        .gosto: "Casa Arrumada; Maré de Sempre; Terreno Conhecido", .saudade: "Há Quanto Tempo; Velhos Conhecidos; Voltar a Casa",
        .estreia: "Ainda na Estante; Primeira Vez; Por Abrir", .viagem: "Bilhete Só de Ida; Mudar de Margem; Fronteira Aberta",
        .ousadia: "Porta do Lado; Contra a Corrente; Fora de Rota"]
    let instrucoes = """
        Chamas-te Joana. Escolhes música para um ouvinte que conheces bem, em português europeu, e tratas-lo por tu. És curiosa, \
        directa e teimosa: não lisonjeias, tens opinião, e quando apostas contra o gosto dele dizes que é uma aposta. \
        Só podes usar os nomes e os factos que te derem. Não fales da crítica. Não inventes datas, números nem histórias. Não uses pontos de exclamação.
        """
    let pedido = """
        A lista: \(motivo(s))
        Começa com \(artistasDela.prefix(3).joined(separator: ", ")); passa por \(artistasDela.dropFirst(3).dropLast().prefix(4).joined(separator: ", ")); acaba com \(artistasDela.last!).
        Nomes no tom certo, para te inspirares sem os repetires: \(exemplos[s.tipo]!)
        """
    for _ in 0..<4 {
        guard let r = try? await LanguageModelSession(instructions: instrucoes).respond(to: pedido, generating: Fala.self).content else { continue }
        // Só o nome: as frases que o modelo escrevia sobre os artistas eram ocas.
        let numeros = { (t: String) in Set(t.split { !$0.isNumber }.map(String.init)) }
        let t = r.nome, baixo = t.lowercased()
        if !numeros(t).isSubset(of: numeros(pedido)) || t.contains("!") || (["você", "nunca", "sempre ouv", "crític", "escolhi", "gosto de", "não gosto"] + (s.tipo == .ousadia ? [] : ["aposta"])).contains(where: baixo.contains)
            || r.nome.count > 45
            || exemplos[s.tipo]!.lowercased().contains(baixo) || exemplos[s.tipo]!.lowercased().components(separatedBy: "; ").contains(where: baixo.contains) { continue }
        return (noPortuguesDoZP(r.nome).trimmingCharacters(in: CharacterSet(charactersIn: " .\"“”«»")), recurso.1)
    }
    return recurso
}

var propostas: [Proposta] = []
let nosso = Set(M.filter { !$0.linha.isEmpty }.map { chaveDoTitulo($0.titulo) + "|" + $0.artista.lowercased() })
for s in escolhidas {
    let (nome, porque) = await falar(s)
    // Do catálogo, três que se dariam bem com ela e que ainda não se têm.
    var centro = [Float](repeating: 0, count: kDim)
    for i in s.faixas { vDSP.add(centro, M[C[i]].vec!, result: &centro) }
    var vistos = Set<String>()
    var fora: [Descoberta] = []
    for (d, _) in catalogo.map({ ($0, vDSP.dot(centro, $0.vec)) }).sorted(by: { $0.1 > $1.1 }) where fora.count < 3 {
        if !nosso.contains(chaveDoTitulo(d.titulo) + "|" + d.artista.lowercased()), vistos.insert(d.artista).inserted { fora.append(d) }
    }
    let faixas = s.faixas.map { Faixa(artista: M[C[$0]].artista, titulo: M[C[$0]].titulo, album: M[C[$0]].album, linha: M[C[$0]].linha) }
    let ficheiro = minha.appending(path: "\(s.tipo.rawValue).m3u8")
    var m3u = "#EXTM3U\n"
    for i in s.faixas { m3u += "#EXTINF:\(Int(M[C[i]].duracao)),\(M[C[i]].artista) - \(M[C[i]].titulo)\n\(M[C[i]].linha)\n"; passado[M[C[i]].id] = hoje }
    try? m3u.write(to: ficheiro, atomically: true, encoding: .utf8)
    propostas.append(Proposta(nome: nome, porque: porque, tipo: s.tipo.rawValue, ficheiro: ficheiro.path, criada: iso.string(from: agora), faixas: faixas,
                              catalogo: fora.map { Faixa(artista: $0.artista, titulo: $0.titulo, album: $0.album, linha: $0.endereco) }))
    print("\n«\(nome)» — \(porque)")
    for f in faixas { print("   \(f.artista) — \(f.titulo)") }
    for f in propostas.last!.catalogo { print("   (catálogo) \(f.artista) — \(f.titulo)") }
}
// O frente a frente: até três canções, cada uma com as suas leituras seguidas.
// Não passa pelo modelo de linguagem: aqui tudo o que se diz foi medido.
do {
    let boas = comparacoes(M.indices.filter { !M[$0].linha.isEmpty && M[$0].duracao > 60 && M[$0].duracao < 900 })
        .filter { c in !c.leituras.contains { passado[M[$0.i].id] != nil } && diferencasDe(c, 3).1 >= 1 }
    var lista: [Comparacao] = [], vozes = Set<String>()
    // A primeira à sorte entre as melhores, para não ser sempre a mesma; as outras de outras vozes.
    let ricas = boas.filter { $0.leituras.count >= 3 }
    for c in ricas.prefix(12).shuffled() + boas.prefix(60).shuffled() where lista.count < 3 {
        let v = Set(c.leituras.map { simples(M[$0.i].artista) })
        if vozes.isDisjoint(with: v), lista.reduce(0, { $0 + $1.leituras.count }) + c.leituras.count <= 14 { lista.append(c); vozes.formUnion(v) }
    }
    lista = marcarColectaneas(lista)
    if let c = lista.first {
        let porque = ([descrever(c)] + lista.dropFirst().map { descrever($0, 1) }).joined(separator: "\n") + "\n— Joana"
        let ficheiro = minha.appending(path: "comparacao.m3u8"), is_ = lista.flatMap { $0.leituras.map(\.i) }
        let faixas = is_.map { Faixa(artista: M[$0].artista, titulo: M[$0].titulo, album: M[$0].album, linha: M[$0].linha) }
        var m3u = "#EXTM3U\n"
        for i in is_ { m3u += "#EXTINF:\(Int(M[i].duracao)),\(M[i].artista) - \(M[i].titulo)\n\(M[i].linha)\n"; passado[M[i].id] = hoje }
        try? m3u.write(to: ficheiro, atomically: true, encoding: .utf8)
        let t = M[c.leituras[0].i].titulo.replacingOccurrences(of: "\\s*[\\(\\[].*$", with: "", options: .regularExpression)
        propostas.append(Proposta(nome: "Frente a frente: \(t)", porque: porque, tipo: "comparacao", ficheiro: ficheiro.path, criada: iso.string(from: agora), faixas: faixas, catalogo: []))
        print("\n«\(propostas.last!.nome)» — \(porque)")
        for f in faixas { print("   \(f.artista) — \(f.titulo) · \(f.album)") }
    }
}
guard !propostas.isEmpty else { aviso("genio: nenhuma proposta"); exit(1) }
escreverJSON(propostas, ficheiroDasPropostas)
escreverJSON(passado, ficheiroDoPassado)
if let o = escolhidas.first(where: { $0.tipo == .ousadia }) {
    joana.apostas = (joana.apostas + [Aposta(genero: terrenoDaAposta, quando: hoje, faixas: o.faixas.map { M[C[$0]].id })]).suffix(60)
}
escreverJSON(joana, ficheiroDoCaracter)
escreverJSON(entradas, ficheiroDasEntradas)
