import { useEffect, useRef, useState } from 'react'
import { createRoot } from 'react-dom/client'
import { Brand, Icon } from '../icons'
import { Access, type Run } from './access'
import { Preview } from './preview'
import { Admin, Devices, Security, type Confirm } from './workspace'
import '../style.css'
import './styles.css'

const api = new Preview()

function Accounts() {
  const [dark,setDark] = useState(() => matchMedia('(prefers-color-scheme: dark)').matches)
  const [page,setPage] = useState('设备管理')
  const [message,setMessage] = useState({text:'',error:false})
  const [proposal,setProposal] = useState<Parameters<Confirm>>()
  const dialog = useRef<HTMLDialogElement>(null)
  useEffect(() => {
    if (proposal) dialog.current?.showModal()
  },[proposal])

  const run: Run = (action, success = '') => {
    try {
      action()
      setMessage({text:success,error:false})
    } catch (error) {
      setMessage({text:error instanceof Error ? error.message : '本次未提交，请重试。', error:true})
    }
    if (!api.me) setPage('设备管理')
  }
  const confirm: Confirm = (...args) => setProposal(args)
  const notice = message.text && <div className={message.error ? 'rg-error' : 'rg-note'} role={message.error ? 'alert' : 'status'}>{message.text}</div>
  const props = {api, run, confirm}
  return <div className={'app accounts' + (dark ? ' dark' : '')}>
    <header className="top">
      <Brand/><span className="page-name">账号与设备</span>
      <div className="rg-row rg-control">
        <span>本地演示</span>
        <button className="rg-light" aria-pressed={api.failNext} onClick={() => run(() => {api.failNext = !api.failNext})}>{api.failNext ? '取消模拟失败' : '模拟下次断网'}</button>
        {api.me && <button className="rg-light" onClick={() => run(() => api.end(true),'会话已失效，请重新登录。')}>模拟会话失效</button>}
        <button className="icon" aria-label={dark ? '浅色模式' : '深色模式'} onClick={() => setDark(!dark)}><Icon name={dark ? 'sun':'moon'}/></button>
      </div>
    </header>
    {!api.me ? <Access api={api} run={run} notice={notice}/> : <div className="rg-shell">
      <nav><div className="rg-profile"><strong>{api.me.label}</strong><p>{api.me.isAdmin ? '管理员样例' : '个人账号'}</p></div>
        {['设备管理','账号安全',...(api.me.isAdmin ? ['管理员']:[])].map(item =>
          <button key={item} aria-current={item === page ? 'page' : undefined} onClick={() => run(() => {
            if (item === '管理员') api.adminData()
            setPage(item)
          })}>
            <Icon name={item === '设备管理' ? 'phone' : item === '账号安全' ? 'monitor' : 'sidebar'} />{item}
          </button>)}
      </nav>
      <main className="rg-content rg-stack">
        {notice}
        {page === '账号安全' ? <Security {...props}/> : page === '管理员' && api.me.isAdmin ? <Admin {...props}/> : <Devices {...props}/>}
      </main>
    </div>}
    <dialog ref={dialog} aria-labelledby="confirm-title" onClose={() => setProposal(undefined)}>
      {proposal && <form method="dialog" className="rg-stack" onSubmit={event => {
        event.preventDefault()
        dialog.current?.close()
        run(proposal[2],proposal[3])
      }}>
        <h2 id="confirm-title">{proposal[0]}</h2><p>{proposal[1]}</p>
        <div className="rg-row"><button className="rg-light" type="button" onClick={() => dialog.current?.close()}>取消</button>
          <button className="rg-danger">确认</button></div>
      </form>}
    </dialog>
  </div>
}
createRoot(document.getElementById('root')!).render(<Accounts/>)
