class GuestProfile {
  const GuestProfile({
    required this.id,
    required this.name,
    required this.createdAt,
  });

  final String id;
  final String name;
  final DateTime createdAt;

  Map<String, Object> toJson() => {
    'id': id,
    'name': name,
    'createdAt': createdAt.toUtc().millisecondsSinceEpoch,
  };

  factory GuestProfile.fromJson(Map<String, dynamic> json) {
    final id = json['id'];
    final name = json['name'];
    final createdAt = json['createdAt'];
    if (id is! String ||
        !RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(id) ||
        name is! String ||
        createdAt is! num) {
      throw const FormatException('Guest profile metadata is invalid.');
    }
    return GuestProfile(
      id: id,
      name: name,
      createdAt: DateTime.fromMillisecondsSinceEpoch(
        createdAt.toInt(),
        isUtc: true,
      ),
    );
  }
}
