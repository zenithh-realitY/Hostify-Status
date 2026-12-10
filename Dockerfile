# syntax=docker/dockerfile:1
FROM python:3.12-slim
WORKDIR /app
RUN pip install --no-cache-dir "discord.py>=2.5,<3" "aiohttp>=3.10,<4"
RUN cat > /app/bot.py <<'PYCODE'
import os
import time
import asyncio
from datetime import datetime, timezone
import aiohttp
import discord
from discord.ext import tasks

URL = 'https://hostifybot.up.railway.app/'
CHANNEL = int(os.environ['STATUS_CHANNEL_ID'])
GUILD_ID = os.environ.get('DISCORD_GUILD_ID')

class StatusBot(discord.Client):
    def __init__(self):
        super().__init__(intents=discord.Intents.default())
        self.tree = discord.app_commands.CommandTree(self)
        self.total = self.successes = 0
        self.last = self.announced = None
        self.failures = 0
        self.session = None
        self.started = time.monotonic()

    async def setup_hook(self):
        self.session = aiohttp.ClientSession(timeout=aiohttp.ClientTimeout(total=8))
        if GUILD_ID:
            guild = discord.Object(id=int(GUILD_ID))
            self.tree.copy_global_to(guild=guild)
            await self.tree.sync(guild=guild)
        else:
            await self.tree.sync()
        self.monitor.start()

    async def close(self):
        self.monitor.cancel()
        if self.session:
            await self.session.close()
        await super().close()

    async def probe(self):
        start = time.monotonic()
        try:
            async with self.session.get(URL, allow_redirects=True) as r:
                return (200 <= r.status < 300, r.status, round((time.monotonic()-start)*1000))
        except (aiohttp.ClientError, asyncio.TimeoutError):
            return (False, None, None)

    def report(self, result, title=None):
        online, code, ms = result
        e = discord.Embed(title=title or ('🟢 Hostify Online' if online else '🔴 Hostify Unreachable'), color=discord.Color.green() if online else discord.Color.red(), url=URL, timestamp=datetime.now(timezone.utc))
        e.add_field(name='Website', value=URL, inline=False)
        e.add_field(name='HTTP status', value=str(code) if code is not None else 'No response')
        e.add_field(name='Response time', value=f'{ms} ms' if ms is not None else 'Unavailable')
        e.add_field(name='Successful checks', value=f'{self.successes/self.total*100:.2f}% ({self.successes}/{self.total})' if self.total else 'No scheduled checks yet', inline=False)
        e.set_footer(text='Checks every 60 seconds • Statistics since bot restart')
        return e

    @tasks.loop(seconds=60)
    async def monitor(self):
        result = await self.probe()
        self.last = result
        self.total += 1
        self.successes += int(result[0])
        self.failures = 0 if result[0] else self.failures + 1
        online = result[0]
        if not online and self.failures < 2:
            return
        if self.announced == online:
            return
        title = ('🟢 Hostify recovered' if self.announced is False else '🟢 Hostify online') if online else '🔴 Hostify outage detected'
        try:
            channel = self.get_channel(CHANNEL) or await self.fetch_channel(CHANNEL)
            await channel.send(embed=self.report(result, title))
            self.announced = online
        except (discord.HTTPException, AttributeError) as e:
            print(f'Status message failed: {e}', flush=True)

    @monitor.before_loop
    async def before_monitor(self):
        await self.wait_until_ready()

bot = StatusBot()

@bot.tree.command(name='status', description='Check the Hostify website right now')
async def status(interaction: discord.Interaction):
    await interaction.response.defer(thinking=True)
    result = await bot.probe()
    await interaction.followup.send(embed=bot.report(result))

bot.run(os.environ['DISCORD_TOKEN'])
PYCODE
RUN cat > /app/welcome.py <<'WELCOME_PY'
import os
from datetime import datetime, timezone
import discord
from discord import app_commands

TOKEN = os.environ.get('WELCOME_BOT_TOKEN', '').strip()
JOIN_CHANNEL = os.environ.get('WELCOME_CHANNEL_ID', '').strip()
LEAVE_CHANNEL = os.environ.get('LEAVE_CHANNEL_ID', '').strip() or JOIN_CHANNEL
ROLE_ID = os.environ.get('AUTO_ROLE_ID', '').strip()
if not TOKEN or not JOIN_CHANNEL:
    raise SystemExit('Welcome bot disabled: missing token or channel.')
JOIN_CHANNEL = int(JOIN_CHANNEL)
LEAVE_CHANNEL = int(LEAVE_CHANNEL)
ROLE_ID = int(ROLE_ID) if ROLE_ID else None
HOME_GUILD = None
settings = {'join': JOIN_CHANNEL, 'leave': LEAVE_CHANNEL, 'role': ROLE_ID}
intents = discord.Intents.default()
intents.members = True
client = discord.Client(intents=intents)
tree = app_commands.CommandTree(client)
synced = False

@client.event
async def on_ready():
    global HOME_GUILD, synced
    print(f'Welcome bot connected as {client.user}', flush=True)
    if synced:
        return
    try:
        channel = client.get_channel(JOIN_CHANNEL) or await client.fetch_channel(JOIN_CHANNEL)
        if not isinstance(channel, discord.TextChannel):
            raise ValueError('WELCOME_CHANNEL_ID must be a server text channel')
        HOME_GUILD = channel.guild.id
        guild = discord.Object(id=HOME_GUILD)
        tree.copy_global_to(guild=guild)
        commands = await tree.sync(guild=guild)
        synced = True
        print(f'Welcome slash commands synced: {len(commands)}', flush=True)
    except (discord.HTTPException, ValueError) as exc:
        print(f'Welcome command setup failed: {type(exc).__name__}', flush=True)

async def post(member, joined, test=False):
    if member.guild.id != HOME_GUILD:
        return False
    target = settings['join' if joined else 'leave']
    try:
        channel = client.get_channel(target) or await client.fetch_channel(target)
        if not isinstance(channel, discord.TextChannel) or channel.guild.id != member.guild.id:
            return False
        title = '👋 Welcome to Hostify!' if joined else '🚪 Member left Hostify'
        if test:
            title = '[TEST] ' + title
        description = (f'Welcome {member.mention}! Thanks for joining {member.guild.name}.\n\nGet started: https://hostifybot.up.railway.app/' if joined else f'**{discord.utils.escape_markdown(member.display_name)}** has left the server.')
        embed = discord.Embed(title=title, description=description, color=0x8B5CF6 if joined else 0xED4245, timestamp=datetime.now(timezone.utc))
        embed.set_thumbnail(url=member.display_avatar.url)
        if member.guild.member_count is not None:
            embed.add_field(name='Members', value=str(member.guild.member_count))
        embed.set_footer(text='Hostify • Community')
        await channel.send(embed=embed, allowed_mentions=discord.AllowedMentions.none())
        return True
    except (discord.HTTPException, AttributeError) as exc:
        print(f'Welcome/leave message failed: {type(exc).__name__}', flush=True)
        return False

# Reject privileged roles, even if the bot has permission to assign them.
def safe_role(role, guild):
    me = guild.me
    if role is None or role.is_default() or role.managed or me is None:
        return False
    if not me.guild_permissions.manage_roles or role >= me.top_role:
        return False
    forbidden = {'administrator', 'ban_members', 'kick_members', 'moderate_members', 'mention_everyone', 'mute_members', 'deafen_members', 'move_members'}
    return not any(enabled and (name.startswith('manage_') or name in forbidden) for name, enabled in role.permissions)

async def assign_member_role(member):
    if member.bot or member.guild.id != HOME_GUILD or not settings['role']:
        return
    role = member.guild.get_role(settings['role'])
    if not safe_role(role, member.guild):
        print('Auto-role skipped: unsafe role or missing permission/hierarchy.', flush=True)
        return
    try:
        await member.add_roles(role, reason='Hostify automatic member role')
    except discord.HTTPException as exc:
        print(f'Auto-role failed: {type(exc).__name__}', flush=True)

@client.event
async def on_member_join(member):
    await assign_member_role(member)
    await post(member, True)

@client.event
async def on_member_remove(member):
    await post(member, False)

async def authorized(interaction, admin=False):
    if HOME_GUILD is None or interaction.guild_id != HOME_GUILD:
        await interaction.response.send_message('This command is only available in the configured Hostify server.', ephemeral=True)
        return False
    if admin and not interaction.permissions.administrator:
        await interaction.response.send_message('Server administrator permission is required.', ephemeral=True)
        return False
    return True

@tree.command(name='help', description='Show Hostify Welcome commands')
async def help_cmd(interaction: discord.Interaction):
    if not await authorized(interaction): return
    e = discord.Embed(title='Hostify Welcome • Commands', color=0x8B5CF6)
    e.description = '`/help` Commands\n`/ping` Latency\n`/botinfo` Bot and settings\n\n**Administrator only**\n`/testwelcome` Test welcome message\n`/testleave` Test leave message\n`/welcome` Change welcome channel\n`/leave` Change leave channel\n`/autorole` Choose or disable auto-role\n\nSettings changed through commands reset to Railway defaults on restart.'
    await interaction.response.send_message(embed=e, ephemeral=True)

@tree.command(name='ping', description='Check welcome bot latency')
async def ping(interaction: discord.Interaction):
    if not await authorized(interaction): return
    await interaction.response.send_message(f'🏓 Pong! {round(client.latency * 1000)} ms', ephemeral=True)

@tree.command(name='botinfo', description='Show welcome bot information and current settings')
async def botinfo(interaction: discord.Interaction):
    if not await authorized(interaction): return
    e = discord.Embed(title='Hostify Welcome', color=0x8B5CF6)
    e.set_thumbnail(url=client.user.display_avatar.url)
    e.add_field(name='Welcome channel', value=f"<#{settings['join']}>")
    e.add_field(name='Leave channel', value=f"<#{settings['leave']}>")
    e.add_field(name='Auto-role', value=f"<@&{settings['role']}>" if settings['role'] else 'Disabled')
    e.add_field(name='Members', value=str(interaction.guild.member_count or 'Unknown'))
    e.set_footer(text='Command settings last until restart')
    await interaction.response.send_message(embed=e, ephemeral=True, allowed_mentions=discord.AllowedMentions.none())

async def test_message(interaction, joined):
    if not await authorized(interaction, admin=True): return
    await interaction.response.defer(ephemeral=True, thinking=True)
    sent = await post(interaction.user, joined, test=True)
    await interaction.followup.send('Test message sent.' if sent else 'Message could not be sent. Check channel and bot permissions.', ephemeral=True)

@tree.command(name='testwelcome', description='Send a test welcome message')
@app_commands.default_permissions(administrator=True)
async def testwelcome(interaction: discord.Interaction):
    await test_message(interaction, True)

@tree.command(name='testleave', description='Send a test leave message')
@app_commands.default_permissions(administrator=True)
async def testleave(interaction: discord.Interaction):
    await test_message(interaction, False)

async def change_channel(interaction, channel, key):
    if not await authorized(interaction, admin=True): return
    me = interaction.guild.me
    if channel.guild.id != HOME_GUILD or me is None:
        await interaction.response.send_message('Choose a channel in this server.', ephemeral=True)
        return
    perms = channel.permissions_for(me)
    if not (perms.view_channel and perms.send_messages and perms.embed_links):
        await interaction.response.send_message('The bot needs View Channel, Send Messages and Embed Links there.', ephemeral=True)
        return
    settings[key] = channel.id
    await interaction.response.send_message(f'Channel set to {channel.mention} until the next restart.', ephemeral=True)

@tree.command(name='welcome', description='Change the welcome channel until restart')
@app_commands.default_permissions(administrator=True)
async def welcome(interaction: discord.Interaction, channel: discord.TextChannel):
    await change_channel(interaction, channel, 'join')

@tree.command(name='leave', description='Change the leave channel until restart')
@app_commands.default_permissions(administrator=True)
async def leave(interaction: discord.Interaction, channel: discord.TextChannel):
    await change_channel(interaction, channel, 'leave')

@tree.command(name='autorole', description='Choose a normal member role, or omit role to disable until restart')
@app_commands.default_permissions(administrator=True)
async def autorole(interaction: discord.Interaction, role: discord.Role | None = None):
    if not await authorized(interaction, admin=True): return
    if role is not None and (role.guild.id != HOME_GUILD or not safe_role(role, interaction.guild)):
        await interaction.response.send_message('Choose a non-privileged role below the bot role. The bot needs Manage Roles.', ephemeral=True)
        return
    settings['role'] = role.id if role else None
    await interaction.response.send_message(f'Auto-role set to {role.mention} until restart.' if role else 'Auto-role disabled until restart.', ephemeral=True, allowed_mentions=discord.AllowedMentions.none())

client.run(TOKEN)
WELCOME_PY
RUN cat > /app/moderation.py <<'MOD_PY'
import os, sqlite3, time, re
from collections import defaultdict, deque
from datetime import timedelta, datetime, timezone
import discord
from discord import app_commands as ac

TOKEN=os.environ['MOD_BOT_TOKEN'].strip()
HOME=None
intents=discord.Intents.default()
intents.message_content=os.getenv('MOD_MESSAGE_CONTENT','').lower() in ('1','true','yes')
client=discord.Client(intents=intents, allowed_mentions=discord.AllowedMentions.none())
class ModTree(ac.CommandTree):
    async def interaction_check(self,i):
        if HOME is None or i.guild_id != HOME:
            await i.response.send_message('This bot is configured for the Hostify server only.',ephemeral=True)
            return False
        return True
    async def on_error(self,i,error):
        error=getattr(error,'original',error)
        if isinstance(error,(ac.MissingPermissions,ac.BotMissingPermissions,discord.Forbidden)):
            msg='Missing permissions or role hierarchy prevents this action.'
        elif isinstance(error,ValueError): msg=str(error)
        elif isinstance(error,discord.HTTPException): msg='Discord refused the request. Check permissions and try again.'
        else:
            msg='Command failed. Check the Railway logs.'
            print('Moderation command error:',type(error).__name__,flush=True)
        await reply(i,msg)
tree=ModTree(client)
db=sqlite3.connect(os.getenv('MOD_DB_PATH','/app/moderation.sqlite3'))
db.executescript('''CREATE TABLE IF NOT EXISTS cases(id INTEGER PRIMARY KEY AUTOINCREMENT,guild INTEGER,user INTEGER,mod INTEGER,action TEXT,reason TEXT,created TEXT,active INTEGER DEFAULT 1);
CREATE TABLE IF NOT EXISTS settings(guild INTEGER,key TEXT,value TEXT,PRIMARY KEY(guild,key));
CREATE TABLE IF NOT EXISTS locks(guild INTEGER,channel INTEGER,previous INTEGER,PRIMARY KEY(guild,channel));''')
db.commit()
def setting(key,default=None):
    row=db.execute('SELECT value FROM settings WHERE guild=? AND key=?',(HOME,key)).fetchone()
    return row[0] if row else default
def store(key,value):
    db.execute('INSERT OR REPLACE INTO settings VALUES(?,?,?)',(HOME,key,str(value)));db.commit()
async def reply(i,message=None,embed=None):
    kwargs={'ephemeral':True,'allowed_mentions':discord.AllowedMentions.none()}
    if message is not None: kwargs['content']=message
    if embed is not None: kwargs['embed']=embed
    if i.response.is_done(): await i.followup.send(**kwargs)
    else: await i.response.send_message(**kwargs)
def command(name,desc,perm=None):
    def wrap(fn):
        if perm:
            fn=ac.checks.has_permissions(**{perm:True})(fn)
            fn=ac.default_permissions(**{perm:True})(fn)
        return tree.command(name=name,description=desc)(ac.guild_only()(fn))
    return wrap

def target(i,m,perm=None):
    g=i.guild; me=g.me
    if m.guild.id!=g.id or m.id in (g.owner_id,i.user.id,client.user.id):
        raise ValueError('You cannot moderate that member.')
    if i.user.id!=g.owner_id and i.user.top_role<=m.top_role:
        raise ValueError('Your role must be above the target role.')
    if not me or me.top_role<=m.top_role:
        raise ValueError('The bot role must be above the target role.')
    if perm and not getattr(me.guild_permissions,perm,False):
        raise ValueError('The bot is missing '+perm.replace('_',' ')+'.')

def valid_role(i,r):
    me=i.guild.me
    if r.is_default() or r.managed or not me or not me.guild_permissions.manage_roles or r>=me.top_role or (i.user.id!=i.guild.owner_id and r>=i.user.top_role):
        raise ValueError('Select an assignable role below your role and the bot role.')
    blocked={'administrator','ban_members','kick_members','moderate_members','mention_everyone','mute_members','deafen_members','move_members','view_audit_log'}
    if any(v and (k.startswith('manage_') or k in blocked) for k,v in r.permissions):
        raise ValueError('This command cannot assign or remove privileged roles.')

def reason_text(reason): return reason.strip()[:400] or 'No reason provided'
async def log(g,actor,action,user,reason):
    reason=reason_text(reason)
    cur=db.execute('INSERT INTO cases(guild,user,mod,action,reason,created) VALUES(?,?,?,?,?,?)',(g.id,user,actor,action,reason,datetime.now(timezone.utc).isoformat()));db.commit()
    case=cur.lastrowid
    cid=setting('log',os.getenv('MOD_LOG_CHANNEL_ID',''))
    if cid:
        try:
            ch=g.get_channel(int(cid))
            if isinstance(ch,discord.TextChannel) and not ch.permissions_for(g.default_role).view_channel:
                e=discord.Embed(title=f'Hostify Moderation • Case #{case}',color=0x8b5cf6,timestamp=datetime.now(timezone.utc),description=f'**Action:** {action}\n**Target ID:** {user}\n**Moderator ID:** {actor}\n**Reason:** {reason}')
                await ch.send(embed=e)
        except (discord.HTTPException,ValueError): print('Moderation log delivery failed.',flush=True)
    return case
async def finish(i,action,user,reason):
    n=await log(i.guild,i.user.id,action,user,reason)
    await reply(i,f'✅ {action} • Case #{n}')

@client.event
async def on_ready():
    global HOME
    if HOME is not None: return
    try:
        gid=os.getenv('MOD_GUILD_ID','').strip()
        if gid: home=int(gid)
        else:
            ch=client.get_channel(int(os.environ['WELCOME_CHANNEL_ID'])) or await client.fetch_channel(int(os.environ['WELCOME_CHANNEL_ID']))
            home=ch.guild.id
        if not client.get_guild(home): raise ValueError('Bot not in configured server')
        guild=discord.Object(id=home);tree.copy_global_to(guild=guild)
        HOME=home
        try: synced=await tree.sync(guild=guild)
        except Exception: HOME=None;raise
        print(f'Moderation bot connected; {len(synced)} slash commands synced.',flush=True)
    except Exception as e: print('Moderation setup failed:',type(e).__name__,flush=True)

@command('modhelp','List moderation commands')
async def modhelp(i:discord.Interaction):
    groups={'Member moderation':'ban, unban, kick, timeout, untimeout, mute, unmute, warn, warnings, delwarn, clearwarns, modhistory, case, nickname','Channel controls':'purge, lock, unlock, slowmode, hide, unhide','Roles':'roleadd, roleremove, roleinfo','Security and setup':'modlog, antispam, antiinvite, antimentions, automod','Information':'userinfo, serverinfo, avatar, channelinfo, modping, modhelp'}
    e=discord.Embed(title='Hostify Moderation',color=0x8b5cf6)
    for k,v in groups.items(): e.add_field(name=k,value=' '.join('`/'+x.strip()+'`' for x in v.split(',')),inline=False)
    await reply(i,embed=e)

@command('ban','Ban a member without deleting message history','ban_members')
async def ban(i:discord.Interaction,member:discord.Member,reason:str='No reason provided'):
    target(i,member,'ban_members');await i.response.defer(ephemeral=True);await member.ban(reason=reason_text(reason),delete_message_seconds=0);await finish(i,'Ban',member.id,reason)
@command('unban','Unban a user by Discord user ID','ban_members')
async def unban(i:discord.Interaction,user_id:str,reason:str='No reason provided'):
    if not user_id.isdigit() or not 0<int(user_id)<2**63: raise ValueError('Enter a valid numeric Discord user ID.')
    await i.response.defer(ephemeral=True);await i.guild.unban(discord.Object(id=int(user_id)),reason=reason_text(reason));await finish(i,'Unban',int(user_id),reason)
@command('kick','Kick a member','kick_members')
async def kick(i:discord.Interaction,member:discord.Member,reason:str='No reason provided'):
    target(i,member,'kick_members');await i.response.defer(ephemeral=True);await member.kick(reason=reason_text(reason));await finish(i,'Kick',member.id,reason)
async def timeout_action(i,member,minutes,reason):
    target(i,member,'moderate_members')
    if member.guild_permissions.administrator: raise ValueError('Discord does not allow timing out administrators.')
    await i.response.defer(ephemeral=True)
    await member.timeout(timedelta(minutes=minutes) if minutes else None,reason=reason_text(reason))
    await finish(i,'Timeout' if minutes else 'Remove timeout',member.id,(f'{minutes} minutes: ' if minutes else '')+reason)
@command('timeout','Timeout a member for up to 28 days','moderate_members')
async def timeout(i:discord.Interaction,member:discord.Member,minutes:ac.Range[int,1,40320],reason:str='No reason provided'):
    await timeout_action(i,member,minutes,reason)
@command('untimeout','Remove a member timeout','moderate_members')
async def untimeout(i:discord.Interaction,member:discord.Member,reason:str='No reason provided'):
    await timeout_action(i,member,0,reason)
@command('mute','Mute a member using a Discord timeout','moderate_members')
async def mute(i:discord.Interaction,member:discord.Member,minutes:ac.Range[int,1,40320]=10,reason:str='No reason provided'):
    await timeout_action(i,member,minutes,reason)
@command('unmute','Remove a member timeout','moderate_members')
async def unmute(i:discord.Interaction,member:discord.Member,reason:str='No reason provided'):
    await timeout_action(i,member,0,reason)
@command('warn','Record a warning and attempt to notify the member','moderate_members')
async def warn(i:discord.Interaction,member:discord.Member,reason:str):
    target(i,member);await i.response.defer(ephemeral=True)
    n=await log(i.guild,i.user.id,'Warn',member.id,reason)
    try: await member.send(f'You received a warning in {i.guild.name}. Reason: {reason_text(reason)}',allowed_mentions=discord.AllowedMentions.none());dm='DM sent.'
    except discord.HTTPException: dm='DM unavailable; warning still recorded.'
    await reply(i,f'Warning #{n}. {dm}')
@command('warnings','View active warnings for a member','moderate_members')
async def warnings(i:discord.Interaction,member:discord.Member):
    rows=db.execute("SELECT id,reason FROM cases WHERE guild=? AND user=? AND action='Warn' AND active=1 ORDER BY id DESC LIMIT 15",(HOME,member.id)).fetchall()
    await reply(i,('\n'.join(f'#{n}: {r[:95]}' for n,r in rows) or 'No active warnings.'))
@command('delwarn','Remove one warning by case number','moderate_members')
async def delwarn(i:discord.Interaction,case_id:int):
    row=db.execute("SELECT user FROM cases WHERE guild=? AND id=? AND action='Warn' AND active=1",(HOME,case_id)).fetchone()
    if not row: raise ValueError('Active warning not found.')
    try: member=i.guild.get_member(row[0]) or await i.guild.fetch_member(row[0])
    except discord.NotFound: member=None
    if member: target(i,member)
    db.execute('UPDATE cases SET active=0 WHERE guild=? AND id=?',(HOME,case_id));db.commit();await finish(i,'Remove warning',row[0],f'Warning #{case_id}')
@command('clearwarns','Clear active warnings for a member','moderate_members')
async def clearwarns(i:discord.Interaction,member:discord.Member,confirm:bool=False):
    target(i,member)
    if not confirm: raise ValueError('Set confirm to true to clear warnings.')
    db.execute("UPDATE cases SET active=0 WHERE guild=? AND user=? AND action='Warn'",(HOME,member.id));db.commit();await finish(i,'Clear warnings',member.id,'Moderator cleared active warnings')
@command('modhistory','Show recent moderation cases for a member','moderate_members')
async def modhistory(i:discord.Interaction,member:discord.Member):
    rows=db.execute('SELECT id,action,reason FROM cases WHERE guild=? AND user=? ORDER BY id DESC LIMIT 15',(HOME,member.id)).fetchall()
    await reply(i,'\n'.join(f'#{n} {a}: {r[:80]}' for n,a,r in rows) or 'No cases.')
@command('case','Show a moderation case','moderate_members')
async def case(i:discord.Interaction,case_id:int):
    row=db.execute('SELECT user,mod,action,reason,created,active FROM cases WHERE guild=? AND id=?',(HOME,case_id)).fetchone()
    if not row: raise ValueError('Case not found.')
    await reply(i,f'Case #{case_id}\nAction: {row[2]}\nTarget ID: {row[0]}\nModerator ID: {row[1]}\nReason: {row[3]}\nDate: {row[4]}\nActive: {bool(row[5])}')
@command('nickname','Change or reset a member nickname','manage_nicknames')
async def nickname(i:discord.Interaction,member:discord.Member,name:str|None=None):
    target(i,member,'manage_nicknames')
    if name and len(name)>32: raise ValueError('Nickname must be at most 32 characters.')
    await i.response.defer(ephemeral=True);await member.edit(nick=name,reason='Hostify moderation');await finish(i,'Nickname',member.id,'Changed or reset nickname')
@command('purge','Delete up to 100 recent messages','manage_messages')
async def purge(i:discord.Interaction,amount:ac.Range[int,1,100],member:discord.Member|None=None):
    ch=i.channel
    if not isinstance(ch,discord.TextChannel): raise ValueError('Use this in a server text channel.')
    p=ch.permissions_for(i.guild.me)
    if not p.manage_messages or not p.read_message_history: raise ValueError('Bot needs Manage Messages and Read Message History.')
    await i.response.defer(ephemeral=True)
    deleted=await ch.purge(limit=amount,check=lambda m:m.author.id==member.id,reason=f'Purge by {i.user.id}') if member else await ch.purge(limit=amount,reason=f'Purge by {i.user.id}')
    await finish(i,'Purge',ch.id,f'Deleted {len(deleted)} messages')
async def channel_flag(i,channel,flag,enabled):
    if not channel.permissions_for(i.user).view_channel or not channel.permissions_for(i.user).manage_channels or not channel.permissions_for(i.user).manage_roles: raise ValueError('Manage Channels and Manage Roles required in target channel.')
    if not channel.permissions_for(i.guild.me).manage_roles: raise ValueError('Bot needs Manage Roles in target channel.')
    role=i.guild.default_role;ow=channel.overwrites_for(role)
    key=f'{channel.id}:{flag}'
    if enabled:
        if setting(key) is not None: raise ValueError('This restriction is already set by Hostify.')
        previous=getattr(ow,flag);store(key,'none' if previous is None else str(int(previous)))
        setattr(ow,flag,False)
    else:
        previous=setting(key)
        if previous is None: raise ValueError('No Hostify restriction recorded for this channel.')
        setattr(ow,flag,None if previous=='none' else bool(int(previous)))
    try: await channel.set_permissions(role,overwrite=None if ow.is_empty() else ow,reason=f'Hostify moderation by {i.user.id}')
    except Exception:
        if enabled: db.execute('DELETE FROM settings WHERE guild=? AND key=?',(HOME,key));db.commit()
        raise
    if not enabled: db.execute('DELETE FROM settings WHERE guild=? AND key=?',(HOME,key));db.commit()
    await finish(i,('Restrict ' if enabled else 'Restore ')+flag,channel.id,'Updated @everyone overwrite; explicit role overrides may still apply')
@command('lock','Deny sending messages for @everyone','manage_channels')
async def lock(i:discord.Interaction,channel:discord.TextChannel):
    await i.response.defer(ephemeral=True);await channel_flag(i,channel,'send_messages',True)
@command('unlock','Restore previous @everyone send permission','manage_channels')
async def unlock(i:discord.Interaction,channel:discord.TextChannel):
    await i.response.defer(ephemeral=True);await channel_flag(i,channel,'send_messages',False)
@command('hide','Deny channel visibility for @everyone','manage_channels')
async def hide(i:discord.Interaction,channel:discord.TextChannel):
    await i.response.defer(ephemeral=True);await channel_flag(i,channel,'view_channel',True)
@command('unhide','Restore previous @everyone view permission','manage_channels')
async def unhide(i:discord.Interaction,channel:discord.TextChannel):
    await i.response.defer(ephemeral=True);await channel_flag(i,channel,'view_channel',False)
@command('slowmode','Set channel slowmode in seconds (0 disables)','manage_channels')
async def slowmode(i:discord.Interaction,channel:discord.TextChannel,seconds:ac.Range[int,0,21600]):
    if not channel.permissions_for(i.user).view_channel or not channel.permissions_for(i.user).manage_channels or not channel.permissions_for(i.guild.me).manage_channels: raise ValueError('Manage Channels required in target channel.')
    await i.response.defer(ephemeral=True);await channel.edit(slowmode_delay=seconds,reason='Hostify moderation');await finish(i,'Slowmode',channel.id,f'{seconds} seconds')
async def role_action(i,member,role,add):
    target(i,member,'manage_roles');valid_role(i,role);await i.response.defer(ephemeral=True)
    if add: await member.add_roles(role,reason='Hostify moderation')
    else: await member.remove_roles(role,reason='Hostify moderation')
    await finish(i,'Add role' if add else 'Remove role',member.id,f'Role ID {role.id}')
@command('roleadd','Give a member a non-privileged role','manage_roles')
async def roleadd(i:discord.Interaction,member:discord.Member,role:discord.Role): await role_action(i,member,role,True)
@command('roleremove','Remove a non-privileged role from a member','manage_roles')
async def roleremove(i:discord.Interaction,member:discord.Member,role:discord.Role): await role_action(i,member,role,False)
@command('modlog','Set a private staff moderation log channel','administrator')
async def modlog(i:discord.Interaction,channel:discord.TextChannel):
    p=channel.permissions_for(i.guild.me)
    if channel.permissions_for(i.guild.default_role).view_channel or not(p.view_channel and p.send_messages and p.embed_links): raise ValueError('Choose a staff-only channel with View Channel, Send Messages and Embed Links for the bot.')
    store('log',channel.id);await reply(i,f'Mod log set to {channel.mention}.')
@command('antispam','Enable or disable message rate protection','administrator')
async def antispam(i:discord.Interaction,enabled:bool): store('spam',int(enabled));await reply(i,f'Anti-spam: {enabled}. Removes messages exceeding 6 per 5 seconds.')
@command('antiinvite','Enable or disable Discord invite filtering','administrator')
async def antiinvite(i:discord.Interaction,enabled:bool):
    if enabled and not intents.message_content: raise ValueError('Enable Message Content Intent in Developer Portal and set MOD_MESSAGE_CONTENT=true in Railway first.')
    store('invite',int(enabled));await reply(i,f'Anti-invite: {enabled}.')
@command('antimentions','Enable or disable mention spam protection','administrator')
async def antimentions(i:discord.Interaction,enabled:bool): store('mentions',int(enabled));await reply(i,f'Anti-mention spam: {enabled}. Removes messages mentioning 6 or more users.')
@command('automod','Show current automatic moderation settings','manage_guild')
async def automod(i:discord.Interaction): await reply(i,'\n'.join(f'{k}: '+('Enabled' if setting(k,'0')=='1' else 'Disabled') for k in ('spam','invite','mentions')))
recent={};last_log={}
@client.event
async def on_message(m):
    if not m.guild or m.guild.id!=HOME or m.author.bot or not isinstance(m.author,discord.Member): return
    if m.author.guild_permissions.manage_messages or not m.channel.permissions_for(m.guild.me).manage_messages: return
    now=time.monotonic();key=(m.guild.id,m.author.id);violation=None
    if setting('spam','0')=='1':
        if len(recent)>5000: recent.clear()
        q=recent.setdefault(key,deque(maxlen=8));q.append(now)
        while q and now-q[0]>5:q.popleft()
        if len(q)>6: violation='Message rate exceeded'
    if setting('mentions','0')=='1' and len(m.mentions)>=6: violation='Mention spam'
    if setting('invite','0')=='1' and intents.message_content and re.search(r'(?:discord\.gg/|discord(?:app)?\.com/invite/)',m.content,re.I):violation='Discord invite'
    if violation:
        try:
            await m.delete()
            if len(last_log)>5000:last_log.clear()
            if now-last_log.get(key,-100)>15:
                last_log[key]=now;await log(m.guild,client.user.id,'AutoMod deletion',m.author.id,violation)
        except discord.HTTPException: pass
@command('userinfo','Display member information')
async def userinfo(i:discord.Interaction,member:discord.Member|None=None):
    m=member or i.user;e=discord.Embed(title=str(m),color=0x8b5cf6);e.set_thumbnail(url=m.display_avatar.url);e.add_field(name='ID',value=str(m.id));e.add_field(name='Account created',value=discord.utils.format_dt(m.created_at,'D'));e.add_field(name='Joined',value=discord.utils.format_dt(m.joined_at,'D') if m.joined_at else 'Unknown');await reply(i,embed=e)
@command('serverinfo','Display server information')
async def serverinfo(i:discord.Interaction):
    g=i.guild;e=discord.Embed(title=g.name,color=0x8b5cf6);e.add_field(name='Members',value=str(g.member_count or 'Unknown'));e.add_field(name='Created',value=discord.utils.format_dt(g.created_at,'D'));e.add_field(name='Channels',value=str(len(g.channels)));await reply(i,embed=e)
@command('avatar','View a member avatar')
async def avatar(i:discord.Interaction,member:discord.Member|None=None):
    m=member or i.user;e=discord.Embed(title=str(m),color=0x8b5cf6);e.set_image(url=m.display_avatar.url);await reply(i,embed=e)
@command('roleinfo','View role information')
async def roleinfo(i:discord.Interaction,role:discord.Role): await reply(i,f'Role: {role.name}\nID: {role.id}\nPosition: {role.position}\nCreated: {discord.utils.format_dt(role.created_at,"D")}')
@command('channelinfo','View text channel information')
async def channelinfo(i:discord.Interaction,channel:discord.TextChannel):
    if not channel.permissions_for(i.user).view_channel:raise ValueError('You cannot view that channel.')
    await reply(i,f'Channel: {channel.mention}\nID: {channel.id}\nSlowmode: {channel.slowmode_delay}s\nCreated: {discord.utils.format_dt(channel.created_at,"D")}')
@command('modping','Check moderation bot latency')
async def modping(i:discord.Interaction): await reply(i,f'Pong! {round(client.latency*1000)} ms')
client.run(TOKEN)
MOD_PY
RUN cat > /app/launch.py <<'LAUNCH_PY'
import os, signal, subprocess, sys, time
children={}
token_keys={'DISCORD_TOKEN','WELCOME_BOT_TOKEN','MOD_BOT_TOKEN'}
def start(name,script,key):
    token=os.getenv(key,'').strip()
    if not token:
        print(f'{name} not configured.',flush=True);return
    if any(token==os.getenv(k,'').strip() for k in token_keys-{key}):
        if key!='DISCORD_TOKEN':
            print(f'{name} disabled: each bot needs a different token.',flush=True);return
    env={k:v for k,v in os.environ.items() if k not in token_keys or k==key}
    children[name]=subprocess.Popen([sys.executable,'-u',script],env=env)
    print(f'Started {name}.',flush=True)
def stop():
    for p in children.values():
        if p.poll() is None:p.terminate()
    for p in children.values():
        try:p.wait(timeout=5)
        except subprocess.TimeoutExpired:p.kill();p.wait()
def shutdown(signum,frame):
    stop();raise SystemExit(0)
signal.signal(signal.SIGTERM,shutdown)
signal.signal(signal.SIGINT,shutdown)
start('status bot','/app/bot.py','DISCORD_TOKEN')
if 'status bot' not in children:raise SystemExit('Status bot token missing.')
if os.getenv('WELCOME_CHANNEL_ID'):start('welcome bot','/app/welcome.py','WELCOME_BOT_TOKEN')
start('moderation bot','/app/moderation.py','MOD_BOT_TOKEN')
status=children['status bot']
try:
    while status.poll() is None:
        for name,p in list(children.items()):
            if name!='status bot' and p.poll() is not None:
                print(f'{name} stopped (exit {p.returncode}); other bots continue.',flush=True);del children[name]
        time.sleep(1)
finally:stop()
raise SystemExit(status.returncode or 0)
LAUNCH_PY
CMD ["python", "-u", "/app/launch.py"]
