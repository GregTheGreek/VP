gh_url=https://httpbin.org/anything/github/runtime
runtime() {
  local name=$1 out
  shift
  if ! command -v "$1" >/dev/null; then echo "SKIP  runtime: $name ($1 not installed)"; return; fi
  for _ in 1 2 3; do
    out=$($vp run -- "$@" 2>&1 | tail -1 | base64 -d 2>/dev/null | base64 -d 2>/dev/null)
    [[ $out == "Bearer $real_github" ]] && break
    sleep 3
  done
  check "runtime: $name" "Bearer $real_github" "$out"
}
auth='Authorization:"Bearer "+process.env.GITHUB_TOKEN'
runtime "Node fetch" node -e "fetch('$gh_url',{headers:{$auth}}).then(r=>r.json()).then(j=>console.log(j.received.Authorization))"
runtime "Node https" node -e "require('https').get('$gh_url',{headers:{$auth}},r=>{let b='';r.on('data',d=>b+=d).on('end',()=>console.log(JSON.parse(b).received.Authorization))})"
runtime "Bun fetch" bun -e "const r=await fetch('$gh_url',{headers:{$auth}});console.log((await r.json()).received.Authorization)"
auth='headers={"Authorization":"Bearer "+os.environ["GITHUB_TOKEN"]}'
runtime "Python urllib" python3 -c "import json,os,urllib.request as u;print(json.load(u.urlopen(u.Request('$gh_url',$auth)))['received']['Authorization'])"
runtime "Python requests" uv run -q --no-project --with requests python -c "import os,requests;print(requests.get('$gh_url',$auth).json()['received']['Authorization'])"
runtime "Python httpx" uv run -q --no-project --with httpx python -c "import os,httpx;print(httpx.get('$gh_url',$auth).json()['received']['Authorization'])"
go_dir=$(mktemp -d)
printf '%s\n' 'package main' 'import ("encoding/json";"fmt";"net/http";"os")' 'func main() {' \
  "	req, _ := http.NewRequest(\"GET\", \"$gh_url\", nil)" \
  '	req.Header.Set("Authorization", "Bearer "+os.Getenv("GITHUB_TOKEN"))' \
  '	res, err := http.DefaultClient.Do(req)' '	if err != nil { fmt.Println(err); return }' \
  '	var j struct{ Received map[string]string }' '	json.NewDecoder(res.Body).Decode(&j)' \
  '	fmt.Println(j.Received["Authorization"])' '}' >"$go_dir/main.go"
PATH=$PATH:$(ls -d ~/.cache/vp/go*/bin 2>/dev/null | tail -1) runtime "Go net/http" go run "$go_dir/main.go"
rm -rf "$go_dir"
