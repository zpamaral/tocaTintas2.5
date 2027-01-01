import glob,sqlite3,subprocess,uuid,unicodedata as U
c=sqlite3.connect('laco.sqlite')
for p in sorted(glob.glob('/var/tmp/Ana Margarida Prado/LA*/*.flac')):
    if '(2)' in p:continue
    m=lambda *a:subprocess.run(['metaflac',*a,p],capture_output=True,text=True).stdout.strip()
    i=str(uuid.uuid4());c.execute('insert into musicas(id,titulo,artista,album,disco,faixa,duracao) values(?,?,?,?,1,?,?)',(i,m('--show-tag=TITLE')[6:],'Ana Margarida Prado','LAÇO',int(p.split('/')[-1][:2]),int(m('--show-total-samples'))/44100))
    c.execute('insert into ficheiros(musica,md5_audio,formato,caminho) values(?,?,?,?)',(i,m('--show-md5sum'),'flac',U.normalize('NFC',p)))
c.commit();print(c.execute('select count(*) from ficheiros').fetchone())
