#!/usr/bin/env python3
"""Build the shortcut through which the bridge writes to Notes.

    scripts/build-notes-shortcut.py           Build, check every action, and sign.
    scripts/build-notes-shortcut.py --check   Fail if the committed unsigned file isn't what this script builds.

The shortcut reads a JSON dictionary with the keys op, title, folder, text and tag (NotesShortcut.input in
the package). It holds Shortcuts' own actions only: no script, network or UI action. A change that isn't a
create acts only when exactly one note has the name `title` in a folder named `folder`.

A changed shortcut gets a new name (BridgePermission.notesShortcutName), so a bridge never runs a shortcut it
wasn't built for.
"""
import argparse
import plistlib
import sqlite3
import subprocess
import sys
from pathlib import Path
from uuid import NAMESPACE_URL, uuid5

NAME = 'Apple Bridge Notes 1'
ROOT = Path(__file__).resolve().parent.parent
FOLDER = ROOT / 'Sources' / 'AppleBridge' / 'Resources' / 'Shortcuts'
UNSIGNED = FOLDER / (NAME + '.unsigned.shortcut')
SIGNED = FOLDER / (NAME + '.shortcut')
KEYS = ['op', 'title', 'folder', 'text', 'tag']

# Shortcuts' condition operators.
IS, CONTAINS = 4, 99
# Control flow has no row in Shortcuts' list of actions, and every shortcut may use it.
CONTROL_FLOW = {'is.workflow.actions.conditional', 'is.workflow.actions.repeat.each'}
# Shortcuts refuses to add a shortcut that holds an action without this visibility bit (macOS 27.0.1).
OFFERED = 4


def uid(label):
    return str(uuid5(NAMESPACE_URL, 'withmarfa/apple-bridge/notes-shortcut/1/' + label)).upper()


def token(value):
    return {'Value': value, 'WFSerializationType': 'WFTextTokenAttachment'}


def out(label, prop=None):
    value = {'Type': 'ActionOutput', 'OutputUUID': uid(label), 'OutputName': label}
    if prop:
        value['Aggrandizements'] = [{'Type': 'WFPropertyVariableAggrandizement', 'PropertyName': prop}]
    return token(value)


def var(name, prop=None):
    value = {'Type': 'Variable', 'VariableName': name}
    if prop:
        value['Aggrandizements'] = [{'Type': 'WFPropertyVariableAggrandizement', 'PropertyName': prop}]
    return token(value)


def tt(tok):
    return {'WFSerializationType': 'WFTextTokenString',
            'Value': {'string': '￼', 'attachmentsByRange': {'{0, 1}': tok['Value']}}}


def action(identifier, label, **params):
    return {'WFWorkflowActionIdentifier': identifier, 'WFWorkflowActionParameters': {'UUID': uid(label), **params}}


def descriptor(identifier):
    return {'AppIntentIdentifier': identifier, 'BundleIdentifier': 'com.apple.Notes',
            'TeamIdentifier': '0000000000', 'Name': 'Notes'}


def native(identifier, label, **params):
    return action('com.apple.Notes.' + identifier, label, AppIntentDescriptor=descriptor(identifier),
                  ShowWhenRun=False, **params)


def text(label, value):
    return action('is.workflow.actions.gettext', label, WFTextActionText=value)


def when(label, source, mode, value):
    return action('is.workflow.actions.conditional', label, GroupingIdentifier=uid(label + '-group'),
                  WFControlFlowMode=0, WFInput={'Type': 'Variable', 'Variable': source}, WFCondition=mode,
                  WFConditionalActionString=value)


def otherwise(label):
    return action('is.workflow.actions.conditional', label + '-else', GroupingIdentifier=uid(label + '-group'),
                  WFControlFlowMode=1)


def end(label):
    return action('is.workflow.actions.conditional', label + '-end', GroupingIdentifier=uid(label + '-group'),
                  WFControlFlowMode=2)


def create(label, markdown):
    # Notes' Create Note matches the folder by containment, and the first line of the text becomes the title.
    return action('com.apple.mobilenotes.SharingExtension', label, WFCreateNoteInput=tt(out('text')),
                  interpretAsMarkdown=markdown, OpenWhenRun=False, folder=out('folder'),
                  AppIntentDescriptor=descriptor('CreateNoteLinkAction'))


def append(label, **extra):
    return action('is.workflow.actions.appendnote', label, WFInput=tt(out('text')), WFNote=out('target'),
                  AppIntentDescriptor=descriptor('AppendToNoteLinkAction'), **extra)


def on(op, steps):
    label = 'op-' + op
    return [when(label, out('op'), IS, op)] + steps + [end(label)]


def build():
    actions = [
        action('is.workflow.actions.comment', 'about', WFCommentActionText=(
            'Apple Bridge writes to Notes through this shortcut. It changes a note only when exactly one note has '
            'the title it\'s given in a folder with the name it\'s given.')),
        action('is.workflow.actions.detect.dictionary', 'request', WFInput=token({'Type': 'ExtensionInput'})),
    ]
    for key in KEYS:
        actions.append(action('is.workflow.actions.getvalueforkey', key + '-value', WFInput=out('request'),
                              WFDictionaryKey=key, WFGetDictionaryValueType='Value'))
        actions.append(text(key, tt(out(key + '-value'))))

    actions.append(when('create-markdown', out('op'), IS, 'create-markdown'))
    actions.append(create('created-markdown', True))
    actions.append(otherwise('create-markdown'))
    actions.append(when('create-text', out('op'), IS, 'create-text'))
    actions.append(create('created-text', False))
    actions.append(otherwise('create-text'))

    # Find Notes matches a name by containment; the loop keeps only the exact name in the exact folder.
    actions.append(action(
        'is.workflow.actions.filter.notes', 'candidates', WFContentItemLimitEnabled=False,
        WFContentItemFilter={'WFSerializationType': 'WFContentPredicateTableTemplate', 'Value': {
            'WFActionParameterFilterPrefix': 1, 'WFContentPredicateBoundedDate': False,
            'WFActionParameterFilterTemplates': [
                {'Property': 'Name', 'Operator': CONTAINS, 'Removable': True,
                 'Values': {'String': tt(out('title'))}}]}}))
    actions.append(action('is.workflow.actions.repeat.each', 'match-loop', GroupingIdentifier=uid('match-loop-group'),
                          WFControlFlowMode=0, WFInput=out('candidates')))
    actions.append(text('candidate-name', tt(var('Repeat Item', 'Name'))))
    actions.append(when('candidate-name-is', out('candidate-name'), IS, tt(out('title'))))
    actions.append(text('candidate-folder', tt(var('Repeat Item', 'Folder'))))
    actions.append(when('candidate-folder-is', out('candidate-folder'), IS, tt(out('folder'))))
    actions.append(action('is.workflow.actions.appendvariable', 'match-add', WFVariableName='matches',
                          WFInput=var('Repeat Item')))
    actions.append(end('candidate-folder-is'))
    actions.append(end('candidate-name-is'))
    actions.append(action('is.workflow.actions.repeat.each', 'match-loop-end',
                          GroupingIdentifier=uid('match-loop-group'), WFControlFlowMode=2))
    actions.append(action('is.workflow.actions.count', 'match-count', Input=var('matches'), WFCountType='Items'))
    actions.append(text('match-count-text', tt(out('match-count'))))
    actions.append(when('exactly-one', out('match-count-text'), IS, '1'))
    actions.append(action('is.workflow.actions.getitemfromlist', 'target', WFInput=var('matches'),
                          WFItemSpecifier='First Item'))
    actions += on('append', [append('appended')])
    actions += on('append-markdown', [append('appended-markdown', interpretAsMarkdown=True)])
    actions += on('prepend', [append('prepended', operation='prepend')])
    actions += on('prepend-markdown', [append('prepended-markdown', operation='prepend', interpretAsMarkdown=True)])
    actions += on('checklist-add', [native('CreateChecklistItemLinkAction', 'item-added', noteEntity=out('target'),
                                           name=tt(out('text')), OpenWhenRun=False)])
    actions += on('pin', [native('PinNotesLinkAction', 'pinned', operation='add', entities=out('target'))])
    actions += on('unpin', [native('PinNotesLinkAction', 'unpinned', operation='remove', entities=out('target'))])
    actions += on('tag-add', [
        native('CreateTagLinkAction', 'tag-made', name=tt(out('tag')), OpenWhenRun=False),
        native('AddTagsToNotesLinkAction', 'tag-added', notes=out('target'), tags=out('tag-made'))])
    actions += on('tag-remove', [
        native('CreateTagLinkAction', 'tag-named', name=tt(out('tag')), OpenWhenRun=False),
        native('RemoveTagsFromNotesLinkAction', 'tag-removed', notes=out('target'), tags=out('tag-named'))])
    actions.append(end('exactly-one'))
    actions.append(end('create-text'))
    actions.append(end('create-markdown'))

    return {'WFWorkflowName': NAME, 'WFWorkflowActions': actions,
            'WFWorkflowClientVersion': '2600', 'WFWorkflowMinimumClientVersion': 900,
            'WFWorkflowMinimumClientVersionString': '900', 'WFWorkflowTypes': [],
            'WFWorkflowHasShortcutInputVariables': True, 'WFWorkflowHasOutputAction': False,
            'WFWorkflowInputContentItemClasses': ['WFStringContentItem', 'WFDictionaryContentItem'],
            'WFWorkflowOutputContentItemClasses': [],
            'WFWorkflowIcon': {'WFWorkflowIconStartColor': 4282601983, 'WFWorkflowIconGlyphNumber': 59507},
            'WFWorkflowImportQuestions': []}


def encoded():
    return plistlib.dumps(build(), fmt=plistlib.FMT_XML, sort_keys=False)


def not_offered(workflow):
    """The actions Shortcuts on this Mac doesn't offer to a shortcut, read from its list of actions."""
    toolkit = Path.home() / 'Library/Shortcuts/ToolKit'
    active = toolkit / 'Tools-active'
    found = [active.resolve()] if active.is_symlink() and active.resolve().exists() else sorted(
        toolkit.glob('Tools-*.sqlite'), key=lambda path: path.stat().st_mtime)
    if not found:
        sys.exit('build-notes-shortcut: Shortcuts\' list of actions is missing; open Shortcuts once and try again.')
    database = sqlite3.connect(f'file:{found[-1]}?mode=ro', uri=True)
    refused = []
    for identifier in sorted({a['WFWorkflowActionIdentifier'] for a in workflow['WFWorkflowActions']}):
        row = database.execute('SELECT visibilityFlags FROM Tools WHERE id = ?', (identifier,)).fetchone()
        if row is None:
            if identifier not in CONTROL_FLOW:
                refused.append(identifier)
        elif not row[0] & OFFERED:
            refused.append(identifier)
    return refused


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--check', action='store_true', help='compare the committed unsigned file with this build')
    arguments = parser.parse_args()
    if arguments.check:
        if not UNSIGNED.exists() or UNSIGNED.read_bytes() != encoded():
            sys.exit(f'build-notes-shortcut: {UNSIGNED.name} isn\'t what this script builds. Run it and commit both files.')
        return
    refused = not_offered(build())
    if refused:
        sys.exit('build-notes-shortcut: Shortcuts on this Mac doesn\'t offer ' + ', '.join(refused))
    FOLDER.mkdir(parents=True, exist_ok=True)
    UNSIGNED.write_bytes(encoded())
    subprocess.run(['shortcuts', 'sign', '--mode', 'anyone', '--input', str(UNSIGNED), '--output', str(SIGNED)],
                   check=True)
    print(SIGNED.relative_to(ROOT))


if __name__ == '__main__':
    main()
