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

TOKEN = os.environ.get('WELCOME_BOT_TOKEN', '').strip()
JOIN_CHANNEL = os.environ.get('WELCOME_CHANNEL_ID', '').strip()
LEAVE_CHANNEL = os.environ.get('LEAVE_CHANNEL_ID', '').strip() or JOIN_CHANNEL
ROLE_ID = os.environ.get('AUTO_ROLE_ID', '').strip()

if not TOKEN or not JOIN_CHANNEL:
    print('Welcome bot disabled: configure WELCOME_BOT_TOKEN and WELCOME_CHANNEL_ID.', flush=True)
    raise SystemExit(0)

try:
    JOIN_CHANNEL = int(JOIN_CHANNEL)
    LEAVE_CHANNEL = int(LEAVE_CHANNEL)
    ROLE_ID = int(ROLE_ID) if ROLE_ID else None
except ValueError:
    raise SystemExit('Welcome/leave channel and auto-role IDs must be numeric.')

intents = discord.Intents.default()
intents.members = True
client = discord.Client(intents=intents)

@client.event
async def on_ready():
    print(f'Welcome bot connected as {client.user}', flush=True)

async def post(member, joined):
    target = JOIN_CHANNEL if joined else LEAVE_CHANNEL
    try:
        channel = client.get_channel(target) or await client.fetch_channel(target)
        if getattr(getattr(channel, 'guild', None), 'id', None) != member.guild.id:
            return
        title = '👋 Welcome to Hostify!' if joined else '👋 Member left Hostify'
        description = (f'Welcome {member.mention}! Thanks for joining {member.guild.name}.\n\nGet started: https://hostifybot.up.railway.app/' if joined else f'**{discord.utils.escape_markdown(member.display_name)}** has left the server.')
        embed = discord.Embed(title=title, description=description, color=0x8B5CF6 if joined else 0xED4245, timestamp=datetime.now(timezone.utc))
        embed.set_thumbnail(url=member.display_avatar.url)
        if member.guild.member_count is not None:
            embed.add_field(name='Members', value=str(member.guild.member_count))
        embed.set_footer(text='Hostify • Community')
        await channel.send(embed=embed, allowed_mentions=discord.AllowedMentions.none())
    except (discord.HTTPException, AttributeError) as exc:
        print(f'Welcome/leave message failed: {type(exc).__name__}', flush=True)

async def assign_member_role(member):
    if not ROLE_ID or member.bot:
        return
    guild = member.guild
    # Only assign roles in the server owning the configured welcome channel.
    try:
        channel = client.get_channel(JOIN_CHANNEL) or await client.fetch_channel(JOIN_CHANNEL)
        if getattr(getattr(channel, 'guild', None), 'id', None) != guild.id:
            return
        role = guild.get_role(ROLE_ID)
        me = guild.me
        if role is None or role.is_default() or role.managed or me is None:
            print('Auto-role skipped: role unavailable or managed.', flush=True)
            return
        if not me.guild_permissions.manage_roles or role >= me.top_role:
            print('Auto-role skipped: missing Manage Roles or role hierarchy.', flush=True)
            return
        if any(getattr(role.permissions, p, False) for p in ('administrator', 'manage_guild', 'manage_roles', 'manage_channels', 'ban_members', 'kick_members', 'moderate_members', 'manage_webhooks', 'manage_messages', 'manage_threads', 'mention_everyone', 'manage_events', 'manage_expressions', 'manage_nicknames')):
            print('Auto-role skipped: choose a normal member role without moderation privileges.', flush=True)
            return
        await member.add_roles(role, reason='Hostify automatic member role')
    except (discord.HTTPException, AttributeError) as exc:
        print(f'Auto-role failed: {type(exc).__name__}', flush=True)

@client.event
async def on_member_join(member):
    await assign_member_role(member)
    await post(member, True)

@client.event
async def on_member_remove(member):
    await post(member, False)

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
