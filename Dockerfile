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
RUN cat > /app/launch.py <<'LAUNCH_PY'
import os
import signal
import subprocess
import sys
import time

status = subprocess.Popen([sys.executable, '-u', '/app/bot.py'])
welcome = None

def shutdown(signum, frame):
    for process in (status, welcome):
        if process is not None and process.poll() is None:
            process.terminate()
    for process in (status, welcome):
        if process is not None:
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
    raise SystemExit(0)

signal.signal(signal.SIGTERM, shutdown)
signal.signal(signal.SIGINT, shutdown)
if os.getenv('WELCOME_BOT_TOKEN') and os.getenv('WELCOME_CHANNEL_ID'):
    if os.getenv('WELCOME_BOT_TOKEN', '').strip() == os.getenv('DISCORD_TOKEN', '').strip():
        print('Welcome bot disabled: use a different Discord bot token.', flush=True)
    else:
        welcome = subprocess.Popen([sys.executable, '-u', '/app/welcome.py'])
        print('Started separate welcome bot.', flush=True)
else:
    print('Welcome bot not configured; status bot continues normally.', flush=True)

try:
    while status.poll() is None:
        if welcome is not None and welcome.poll() is not None:
            print('Welcome bot stopped; status bot remains running. Check token, intents, and channel settings.', flush=True)
            welcome = None
        time.sleep(1)
finally:
    if welcome is not None and welcome.poll() is None:
        welcome.terminate()
        try:
            welcome.wait(timeout=5)
        except subprocess.TimeoutExpired:
            welcome.kill()
raise SystemExit(status.returncode or 0)
LAUNCH_PY
CMD ["python", "-u", "/app/launch.py"]
