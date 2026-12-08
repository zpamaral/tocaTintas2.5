// Lê nomes, um por linha, e escreve «ZPChaveComparavel TAB ZPChaveDoAlbum TAB
// ZPChaveDoArtista» de cada um, pelo cabeçalho verdadeiro. Usado por testar-albuns.py.
#import "../tocaTintas/ZPChaveDoAlbum.h"
int main(void) { @autoreleasepool {
    NSData *d = [NSFileHandle.fileHandleWithStandardInput readDataToEndOfFile];
    NSString *todos = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    NSMutableString *o = [NSMutableString string];
    for (NSString *l in [todos componentsSeparatedByString:@"\n"]) {
        if (!l.length) continue;
        [o appendFormat:@"%@\t%@\t%@\n", ZPChaveComparavel(l), ZPChaveDoAlbum(l), ZPChaveDoArtista(l, @"")];
    }
    [NSFileHandle.fileHandleWithStandardOutput writeData:[o dataUsingEncoding:NSUTF8StringEncoding]];
}}
