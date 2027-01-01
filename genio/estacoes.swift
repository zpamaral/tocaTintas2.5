//
//  estacoes.swift
//
//  Quando o ZP limpa muitas faixas de uma estação, há uma razão: quase sempre uma
//  só. Ela procura-a, pergunta se era isso e, com um «Sim», fica a regra para as
//  estações dessa semente, e só para essas: ninguém fica malvisto por ter caído em
//  má companhia (2027-01-01: 39 faixas, de Elvis a Nina Simone, numa estação de fado).
//

import Foundation

let ficheiroDasRegras = minha.appending(path: "regras-das-estacoes.json")   // lê-o o tocaTintas (ZPRegraDaEstacao)

extension Cerebro {
    struct Limpeza: Decodable { let semente: String, ficaram: [String], sairam: [String] }

    // Devolve a pergunta feita, se houve razão que se visse e ainda não a tinha feito.
    func reparar(_ l: Limpeza) -> String? {
        struct Regras: Decodable { let origens: [String: [String]]?, generosDoMusica: [String: String]?, artistasDoMusica: [String: String]? }
        let regras = lerJSON(dados.appending(path: "origens.json"), Regras.self)
        var doArtista: [String: [String: Int]] = [:]
        for m in M where !m.linha.isEmpty && !m.linha.hasPrefix("musica:") && !m.genero.isEmpty { doArtista[simples(m.artista), default: [:]][m.genero, default: 0] += 1 }
        let aMao = Dictionary((regras?.artistasDoMusica ?? [:]).map { (simples($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
        // A origem, como o vectorizar a tira: a do ficheiro, a dada à mão, a dos ficheiros do artista, a do género do Música.
        func origem(_ i: Int) -> String {
            if !M[i].linha.hasPrefix("musica:") { return M[i].genero }
            let a = simples(M[i].artista)
            return aMao[a] ?? doArtista[a]?.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key ?? regras?.generosDoMusica?[M[i].genero] ?? M[i].genero
        }
        let ficaram = l.ficaram.compactMap(daLinha), sairam = l.sairam.compactMap(daLinha)
        guard sairam.count >= 8, ficaram.count >= 3, let s = daLinha(l.semente) else { return nil }
        let estacao = "Na estação de «\(semParenteses(M[s].titulo))», tiraste \(sairam.count) faixas"
        func fazer(_ o: String, _ t: String) -> String? {
            var ha = false
            memoria.faz("SELECT 1 FROM perguntas WHERE chave = ?", ["estacao|\(l.semente)|\(o)"]) { _ in ha = true }
            if ha { return nil }
            perguntar("estacao|\(l.semente)|\(o)", t, "estacao|" + l.semente, "estacao", o, peso: 9, (congruencia: nil, apoio: 1))
            return t
        }
        // Um artista que saiu todo, e que era quase tudo o que saiu.
        let porArtista = Dictionary(grouping: sairam) { simples(M[$0].artista) }
        if let (a, q) = porArtista.max(by: { $0.value.count < $1.value.count }), q.count >= 6, q.count * 10 >= sairam.count * 6, a != simples(M[s].artista), !ficaram.contains(where: { simples(M[$0].artista) == a }) {
            return fazer("artista:" + M[q[0]].artista, "\(estacao), \(q.count == sairam.count ? "todas" : "\(q.count) delas") de \(M[q[0]].artista). É só nesta estação que não fazem falta?")
        }
        // Uma origem que quase todas as que ficaram têm, e quase nenhuma das que saíram.
        let contas = Dictionary(grouping: ficaram.map(origem).filter { !$0.isEmpty }, by: { $0 }).mapValues(\.count)
        guard let g = contas.max(by: { ($0.value, $1.key) < ($1.value, $0.key) })?.key else { return nil }
        let admite = Set((regras?.origens?[g] ?? []) + [g])
        let dentro = sairam.filter { admite.contains(origem($0)) }.count
        guard ficaram.filter({ admite.contains(origem($0)) }).count * 4 >= ficaram.count * 3, dentro * 5 <= sairam.count else { return nil }
        var vistos = Set<String>()
        let gente = sairam.filter { !admite.contains(origem($0)) }.sorted { M[$0].total > M[$1].total }.map { M[$0].artista }.filter { vistos.insert(simples($0)).inserted }.prefix(2)
        return fazer("origem:" + g, "\(estacao), e \(dentro == 0 ? "nenhuma" : "quase nenhuma") era \(emPortuguesDoCerebro(g)). Era só por isso, e não por embirrares com \(enumerar(Array(gente)))?")
    }

    // A resposta: com «sim» fica a regra; e ela diz o que percebeu.
    func responderDaEstacao(_ semente: String, _ o: String, _ valor: String) -> String? {
        let chave = String(semente.dropFirst("estacao|".count)), v = String(o.drop { $0 != ":" }.dropFirst()), deArtista = o.hasPrefix("artista:")
        let nome = daLinha(chave).map { "«\(semParenteses(M[$0].titulo))»" } ?? "essa faixa"
        if valor == "não" { return "Então enganei-me na razão. Diz-me tu o que lhes faltava, que eu gosto de saber." }
        guard valor == "sim" else { return nil }
        var todas = (try? Data(contentsOf: ficheiroDasRegras)).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: [String: Any]] ?? [:]
        var r = todas[chave] ?? [:]
        if deArtista { r["semArtistas"] = Array(Set((r["semArtistas"] as? [String] ?? []) + [v])).sorted() } else { r["origem"] = v }
        todas[chave] = r
        guard let d = try? JSONSerialization.data(withJSONObject: todas, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]), (try? d.write(to: ficheiroDasRegras, options: .atomic)) != nil else { return "Percebi, mas não consegui guardar a regra." }
        return deArtista ? "Combinado: nas estações de \(nome), \(v) fica à porta. Nas outras, entra como sempre."
                         : "Combinado: nas estações de \(nome), só entra \(emPortuguesDoCerebro(v)) e o que for da família. Os outros não têm culpa: estavam na festa errada."
    }
}
