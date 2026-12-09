async function main() {
  const { pathToFileURL } = await import('node:url')
  const { Octokit } = await import(pathToFileURL(process.argv[2] + '/node_modules/@octokit/rest/dist-src/index.js'))
  const client = new Octokit({ auth: process.env.GH_TOKEN })
  const { data } = await client.rest.apps.listReposAccessibleToInstallation()
  if (data.repositories[0].full_name !== 'vp-signing/repo') throw new Error('unexpected installation repository')
  console.log('sdk-ok')
}

main().catch(error => { console.error(error.message); process.exitCode = 1 })
