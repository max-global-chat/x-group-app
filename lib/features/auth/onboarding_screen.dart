import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../../app/app_state.dart';
import '../../data/auth/profile_photo.dart';
import 'handle_card.dart';

/// Post-signup onboarding: photo or avatar, bio, invite link/QR.
/// Everything is skippable; nothing here asks for a phone number
/// or contacts. The invite link contains only the username.
class OnboardingScreen extends StatefulWidget {
  const OnboardingScreen({super.key, required this.state});
  final AppState state;

  @override
  State<OnboardingScreen> createState() => _OnboardingScreenState();
}

class _OnboardingScreenState extends State<OnboardingScreen> {
  final _bio = TextEditingController();
  int _avatarColor = 0;
  static const _colors = [
    Colors.deepOrange,
    Colors.teal,
    Colors.indigo,
    Colors.pink,
    Colors.green,
    Colors.brown,
  ];

  @override
  void initState() {
    super.initState();
    _bio.text = widget.state.profile.bio ?? '';
  }

  @override
  void dispose() {
    _bio.dispose();
    super.dispose();
  }

  String get _initials => initialsFor(
    displayName: widget.state.profile.displayName,
    username: widget.state.effectiveUsername,
  );

  Future<void> _pickPhoto() async {
    final picked = await ImagePicker().pickImage(
      source: ImageSource.gallery,
      maxWidth: 512,
      maxHeight: 512,
    );
    if (picked == null) return;
    final bytes = await picked.readAsBytes();
    try {
      // Square-crop WebP 512, optimistic initials, 5/hour.
      await widget.state.setProfilePhotoBytes(bytes);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('$e'.replaceFirst('Bad state: ', ''))),
        );
      }
    }
    if (mounted) setState(() {});
  }

  Future<void> _finish() async {
    await widget.state.setBio(_bio.text);
    await widget.state.markOnboardingDone();
    if (mounted) Navigator.of(context).pop(true);
  }

  @override
  Widget build(BuildContext context) {
    final username = widget.state.effectiveUsername;
    final photo = widget.state.profile.photo;
    return Scaffold(
      appBar: AppBar(title: const Text('Make it yours')),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          const Text(
            'Add a photo and a short bio so friends recognise you. '
            'No phone number, no contacts upload — your chats stay '
            'on this phone.',
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 20),
          Center(
            child: CircleAvatar(
              radius: 48,
              backgroundColor: _colors[_avatarColor],
              backgroundImage: photo == null
                  ? null
                  : MemoryImage(base64Decode(photo.split(',').last)),
              child: photo == null
                  ? Text(
                      _initials,
                      style: const TextStyle(fontSize: 34, color: Colors.white),
                    )
                  : null,
            ),
          ),
          const SizedBox(height: 10),
          Center(
            child: Wrap(
              spacing: 8,
              children: [
                for (var i = 0; i < _colors.length; i++)
                  GestureDetector(
                    onTap: () => setState(() => _avatarColor = i),
                    child: CircleAvatar(
                      radius: 14,
                      backgroundColor: _colors[i],
                      child: _avatarColor == i
                          ? const Icon(
                              Icons.check,
                              size: 16,
                              color: Colors.white,
                            )
                          : null,
                    ),
                  ),
              ],
            ),
          ),
          TextButton.icon(
            onPressed: _pickPhoto,
            icon: const Icon(Icons.photo_camera_outlined),
            label: const Text('Choose a photo'),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _bio,
            maxLength: 160,
            maxLines: 3,
            decoration: const InputDecoration(
              labelText: 'Bio',
              hintText: 'Say hello…',
            ),
          ),
          if (username != null) ...[
            const SizedBox(height: 16),
            HandleCard(
              username: username,
              displayName: widget.state.profile.displayName,
              photoDataUrl: photo,
              bio: _bio.text,
            ),
          ],
          const SizedBox(height: 16),
          FilledButton(onPressed: _finish, child: const Text('Done')),
          TextButton(
            onPressed: () async {
              await widget.state.markOnboardingDone();
              if (context.mounted) Navigator.of(context).pop(false);
            },
            child: const Text('Skip for now'),
          ),
        ],
      ),
    );
  }
}
